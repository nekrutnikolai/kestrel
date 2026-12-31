import AppKit
import Metal
import MetalKit
import QuartzCore
import SwiftUI
import simd

/// 120Hz Display P3 `MTKView` viewport for color-neutral RAW inspection.
///
/// Designed per Apple's Human Interface Guidelines for macOS media/photo canvases
/// (https://developer.apple.com/design/human-interface-guidelines), supporting
/// cursor-stable exponential zoom, aspect-ratio-clamped trackpad/mouse pan,
/// double-click true 1:1 `100%` loupe toggle, VoiceOver accessibility metadata,
/// and real-time Metal mip-aware Sobel focus peaking.
public struct MetalImageViewport: NSViewRepresentable {
    public let metalContext: MetalContext
    public let texture: MTLTexture?
    @Binding public var zoomScale: Float
    @Binding public var panOffset: SIMD2<Float>
    @Binding public var drawableSize: CGSize
    public let exposureEV: Float
    public let focusPeaking: Bool
    public let accessibilityDescription: String
    public let onDoubleClick: () -> Void
    public let onHighZoomRequested: () -> Void

    /// Creates a Metal Display P3 image viewport.
    ///
    /// Args:
    ///   metalContext: Shared Apple Silicon Metal rendering context.
    ///   texture: Current Display P3 `.rgba16Float` texture to sample.
    ///   zoomScale: Binding to current magnification factor (`1.0` = Fit).
    ///   panOffset: Binding to NDC pan offset vector.
    ///   drawableSize: Binding updated whenever the `MTKView` backing pixel size changes.
    ///   exposureEV: Exposure preview adjustment in stops.
    ///   focusPeaking: Whether to render the cyan Sobel focus-peaking overlay.
    ///   accessibilityDescription: VoiceOver summary for the displayed image.
    ///   onDoubleClick: Callback triggered on double-click (toggles Fit / 1:1 100%).
    ///   onHighZoomRequested: Callback triggered when manual zoom exceeds 4K preview resolution.
    public init(
        metalContext: MetalContext,
        texture: MTLTexture?,
        zoomScale: Binding<Float>,
        panOffset: Binding<SIMD2<Float>>,
        drawableSize: Binding<CGSize>,
        exposureEV: Float,
        focusPeaking: Bool,
        accessibilityDescription: String,
        onDoubleClick: @escaping () -> Void,
        onHighZoomRequested: @escaping () -> Void
    ) {
        self.metalContext = metalContext
        self.texture = texture
        self._zoomScale = zoomScale
        self._panOffset = panOffset
        self._drawableSize = drawableSize
        self.exposureEV = exposureEV
        self.focusPeaking = focusPeaking
        self.accessibilityDescription = accessibilityDescription
        self.onDoubleClick = onDoubleClick
        self.onHighZoomRequested = onHighZoomRequested
    }

    /// Creates the `MTKViewDelegate` coordinator managing draw passes and clamped transforms.
    public func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    /// Creates and configures the interactive 120Hz Display P3 `MTKView`.
    public func makeNSView(context: Context) -> InteractiveMTKView {
        let view = InteractiveMTKView(frame: .zero, device: metalContext.device)
        view.colorPixelFormat = .rgba16Float
        view.colorspace = metalContext.displayP3ColorSpace
        view.framebufferOnly = true
        view.autoResizeDrawable = false
        view.clearColor = MTLClearColor(red: 0.118, green: 0.118, blue: 0.125, alpha: 1.0)
        view.enableSetNeedsDisplay = true
        view.isPaused = true
        view.preferredFramesPerSecond = 120
        (view.layer as? CAMetalLayer)?.presentsWithTransaction = false
        view.delegate = context.coordinator
        view.coordinator = context.coordinator
        view.setAccessibilityRole(.image)
        view.setAccessibilityLabel(accessibilityDescription)
        return view
    }

    /// Synchronizes SwiftUI state bindings with the underlying `InteractiveMTKView` and schedules redraw.
    public func updateNSView(_ nsView: InteractiveMTKView, context: Context) {
        context.coordinator.parent = self
        nsView.setAccessibilityLabel(accessibilityDescription)
        nsView.needsDisplay = true
    }

    /// Custom `MTKView` subclass handling trackpad pinch magnification, scroll-wheel pan/zoom,
    /// drag panning, double-click 1:1 toggle, and macOS accessibility metadata.
    public final class InteractiveMTKView: MTKView {
        weak var coordinator: Coordinator?
        private var lastDragPoint: NSPoint?

        public override var acceptsFirstResponder: Bool { false }

        public override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            syncPositiveDrawableSize()
        }

        public override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            syncPositiveDrawableSize()
        }

        public override func viewDidChangeBackingProperties() {
            super.viewDidChangeBackingProperties()
            syncPositiveDrawableSize()
        }

        private func syncPositiveDrawableSize() {
            guard bounds.width >= 1.0, bounds.height >= 1.0 else { return }
            let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
            let pixelW = round(bounds.width * scale)
            let pixelH = round(bounds.height * scale)
            guard pixelW >= 1.0, pixelH >= 1.0 else { return }
            let target = CGSize(width: pixelW, height: pixelH)
            if abs(drawableSize.width - target.width) > 0.5 || abs(drawableSize.height - target.height) > 0.5 {
                drawableSize = target
            }
        }

        public override func magnify(with event: NSEvent) {
            coordinator?.applyExponentialZoom(exponentDelta: Float(event.magnification), in: self)
        }

        public override func scrollWheel(with event: NSEvent) {
            if event.modifierFlags.contains(.option) || event.modifierFlags.contains(.command) {
                let step = Float(event.scrollingDeltaY) * (event.hasPreciseScrollingDeltas ? 0.008 : 0.06)
                coordinator?.applyExponentialZoom(exponentDelta: step, in: self)
            } else {
                let w = max(Float(bounds.width), 1)
                let h = max(Float(bounds.height), 1)
                coordinator?.applyPanDelta(
                    dx: Float(event.scrollingDeltaX) * 2.0 / w,
                    dy: -Float(event.scrollingDeltaY) * 2.0 / h,
                    in: self
                )
            }
        }

        /// Handles primary mouse-down events for double-click 1:1 loupe toggling and drag panning.
        ///
        /// Resigns active text-field focus (`NSText` / `NSTextView`, such as `NSSearchField`'s field
        /// editor after `⌘F` search) before processing canvas gestures per Apple's Human Interface
        /// Guidelines (https://developer.apple.com/design/human-interface-guidelines) so arrow-key
        /// photo navigation responds immediately after clicking the Loupe canvas.
        ///
        /// Args:
        ///   event: AppKit mouse-down event delivered to the Metal viewport.
        public override func mouseDown(with event: NSEvent) {
            if let responder = window?.firstResponder,
               responder is NSText || responder is NSTextView {
                window?.makeFirstResponder(nil)
            }
            if event.clickCount == 2 {
                coordinator?.handleDoubleClick()
                lastDragPoint = nil
            } else {
                lastDragPoint = convert(event.locationInWindow, from: nil)
            }
        }

        public override func mouseDragged(with event: NSEvent) {
            let current = convert(event.locationInWindow, from: nil)
            if let prev = lastDragPoint {
                let w = max(Float(bounds.width), 1)
                let h = max(Float(bounds.height), 1)
                coordinator?.applyPanDelta(
                    dx: Float(current.x - prev.x) * 2.0 / w,
                    dy: Float(current.y - prev.y) * 2.0 / h,
                    in: self
                )
            }
            lastDragPoint = current
        }

        public override func mouseUp(with event: NSEvent) {
            lastDragPoint = nil
        }
    }

    /// `@MainActor` `MTKViewDelegate` implementing aspect-aware pan clamping and Display P3 rendering.
    @MainActor
    public final class Coordinator: NSObject, MTKViewDelegate {
        var parent: MetalImageViewport
        private var lastReportedDrawableSize: CGSize = .zero

        init(parent: MetalImageViewport) {
            self.parent = parent
        }

        /// Computes aspect-fit NDC scale `(fitX, fitY)` for a texture inside `view`.
        func computeFitScale(in view: MTKView) -> SIMD2<Float> {
            guard let tex = parent.texture else { return SIMD2<Float>(1, 1) }
            let viewW = max(Float(view.drawableSize.width), 1)
            let viewH = max(Float(view.drawableSize.height), 1)
            let viewAspect = viewW / viewH
            let imgAspect = Float(max(tex.width, 1)) / Float(max(tex.height, 1))

            var fitScale = SIMD2<Float>(1, 1)
            if imgAspect > viewAspect {
                fitScale.y = viewAspect / imgAspect
            } else {
                fitScale.x = imgAspect / viewAspect
            }
            return fitScale
        }

        /// Clamps a candidate NDC `pan` vector per-axis so image edges cannot be dragged across empty canvas void.
        func clampPan(_ pan: SIMD2<Float>, zoom: Float, fitScale: SIMD2<Float>) -> SIMD2<Float> {
            let halfExtent = fitScale * zoom
            let maxPanX = max(0.0, halfExtent.x - 1.0)
            let maxPanY = max(0.0, halfExtent.y - 1.0)
            return SIMD2<Float>(
                max(-maxPanX, min(maxPanX, pan.x)),
                max(-maxPanY, min(maxPanY, pan.y))
            )
        }

        func applyExponentialZoom(exponentDelta: Float, in view: MTKView) {
            // Exponential zoom `zoom * exp(delta)` prevents negative inversion on fast scroll flicks.
            let clampedDelta = max(-1.2, min(1.2, exponentDelta))
            let nextZoom = max(1.0, min(16.0, parent.zoomScale * exp(clampedDelta)))
            let fitScale = computeFitScale(in: view)
            parent.zoomScale = nextZoom
            parent.panOffset = (nextZoom <= 1.005)
                ? .zero
                : clampPan(parent.panOffset, zoom: nextZoom, fitScale: fitScale)

            if nextZoom >= 1.8 {
                parent.onHighZoomRequested()
            }
        }

        func applyPanDelta(dx: Float, dy: Float, in view: MTKView) {
            guard parent.zoomScale > 1.005 else {
                parent.panOffset = .zero
                return
            }
            let fitScale = computeFitScale(in: view)
            let candidate = SIMD2<Float>(parent.panOffset.x + dx, parent.panOffset.y + dy)
            parent.panOffset = clampPan(candidate, zoom: parent.zoomScale, fitScale: fitScale)
        }

        func handleDoubleClick() {
            parent.onDoubleClick()
        }

        /// Updates tracked drawable dimensions and schedules a redraw when window backing scale or size changes.
        public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
            if size.width >= 1.0 && size.height >= 1.0,
               abs(size.width - lastReportedDrawableSize.width) > 1.5 ||
               abs(size.height - lastReportedDrawableSize.height) > 1.5 {
                lastReportedDrawableSize = size
                Task { @MainActor in
                    if abs(size.width - self.parent.drawableSize.width) > 1.5 ||
                       abs(size.height - self.parent.drawableSize.height) > 1.5 {
                        self.parent.drawableSize = size
                    }
                    let fit = self.computeFitScale(in: view)
                    let clamped = self.clampPan(self.parent.panOffset, zoom: self.parent.zoomScale, fitScale: fit)
                    if simd_distance(clamped, self.parent.panOffset) > 0.0005 {
                        self.parent.panOffset = clamped
                    }
                }
            }
            view.needsDisplay = true
        }

        /// Encodes a single Display P3 `.rgba16Float` viewport draw pass with mipmapped linear filtering.
        public func draw(in view: MTKView) {
            guard view.drawableSize.width >= 1.0, view.drawableSize.height >= 1.0 else { return }

            guard let drawable = view.currentDrawable,
                  let rpd = view.currentRenderPassDescriptor,
                  let commandBuffer = parent.metalContext.commandQueue.makeCommandBuffer(),
                  let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: rpd) else {
                return
            }

            if let tex = parent.texture {
                let fitScale = computeFitScale(in: view)
                let clampedPan = clampPan(parent.panOffset, zoom: parent.zoomScale, fitScale: fitScale)

                var uniforms = ViewportUniforms(
                    scale: fitScale * parent.zoomScale,
                    pan: clampedPan,
                    exposureEV: parent.exposureEV,
                    focusPeaking: parent.focusPeaking ? 0.85 : 0.0,
                    texelSize: SIMD2<Float>(1.0 / Float(max(tex.width, 1)), 1.0 / Float(max(tex.height, 1)))
                )

                encoder.setRenderPipelineState(parent.metalContext.viewportPipeline)
                encoder.setVertexBytes(&uniforms, length: MemoryLayout<ViewportUniforms>.stride, index: 0)
                encoder.setFragmentBytes(&uniforms, length: MemoryLayout<ViewportUniforms>.stride, index: 0)
                encoder.setFragmentTexture(tex, index: 0)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            }

            encoder.endEncoding()
            commandBuffer.present(drawable)
            commandBuffer.commit()
        }
    }
}
