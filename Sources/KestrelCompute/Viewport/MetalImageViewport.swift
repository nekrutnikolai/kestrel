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

        /// Resigns active text-field focus (`NSText` / `NSTextView`, such as `NSSearchField`'s field
        /// editor after `⌘F` search) so trackpad and pointer gestures on the Loupe canvas immediately
        /// return keyboard focus to photo browsing per Apple's Human Interface Guidelines
        /// (https://developer.apple.com/design/human-interface-guidelines).
        private func resignTextFieldFocusIfNeeded() {
            if let responder = window?.firstResponder,
               responder is NSText || responder is NSTextView {
                window?.makeFirstResponder(nil)
            }
        }

        /// Converts an AppKit event's window location into clamped normalized device coordinates
        /// (`[-1, 1]²`, `+X` right, `+Y` up) for cursor-anchored zoom gestures.
        ///
        /// Follows Apple's Human Interface Guidelines
        /// (https://developer.apple.com/design/human-interface-guidelines) so pinch, modifier-scroll,
        /// and double-click `1:1` magnification keep the image pixel under the pointer stationary.
        ///
        /// Args:
        ///   event: AppKit input event (`magnify`, `scrollWheel`, or `mouseDown`).
        ///
        /// Returns:
        ///   Clamped pointer position in `[-1, 1]²` NDC, or `.zero` when view bounds are degenerate.
        ///
        /// Note:
        ///   AppKit's `MTKView` uses non-flipped coordinates (`isFlipped == false`), so `local.y`
        ///   increases bottom-to-top, matching Metal's clip-space `+Y` axis directly.
        public func cursorNDC(for event: NSEvent) -> SIMD2<Float> {
            guard bounds.width >= 1.0, bounds.height >= 1.0 else { return .zero }
            let local = convert(event.locationInWindow, from: nil)
            let rawNDC = SIMD2<Float>(
                (Float(local.x - bounds.origin.x) / max(Float(bounds.width), 1.0)) * 2.0 - 1.0,
                (Float(local.y - bounds.origin.y) / max(Float(bounds.height), 1.0)) * 2.0 - 1.0
            )
            return simd_clamp(rawNDC, SIMD2<Float>(repeating: -1.0), SIMD2<Float>(repeating: 1.0))
        }

        /// Handles trackpad pinch-to-zoom magnification gestures on the Loupe canvas, anchoring
        /// magnification on the live pointer position.
        ///
        /// Resigns active text-field focus before applying cursor-anchored exponential zoom per
        /// Apple's Human Interface Guidelines
        /// (https://developer.apple.com/design/human-interface-guidelines) so keyboard navigation
        /// responds immediately after trackpad interaction.
        ///
        /// Args:
        ///   event: AppKit magnification gesture event delivered to the Metal viewport.
        public override func magnify(with event: NSEvent) {
            resignTextFieldFocusIfNeeded()
            coordinator?.applyExponentialZoom(
                exponentDelta: Float(event.magnification),
                anchorNDC: cursorNDC(for: event),
                in: self
            )
        }

        /// Handles 120 Hz two-finger trackpad panning (including inertial momentum phases),
        /// discrete scroll-wheel panning, and modifier-scroll cursor-anchored exponential zoom
        /// (`⌥`/`⌘` + scroll).
        ///
        /// Preserves exact `1:1` point tracking for precision trackpads
        /// (`hasPreciseScrollingDeltas == true`) and scales line-based external mouse wheels by
        /// `10.0` points per step per Apple's Human Interface Guidelines
        /// (https://developer.apple.com/design/human-interface-guidelines).
        ///
        /// Args:
        ///   event: AppKit scroll-wheel event delivered to the Metal viewport.
        ///
        /// Note:
        ///   Zero-delta events (such as momentum termination packets) are ignored to avoid
        ///   redundant draw invalidations.
        public override func scrollWheel(with event: NSEvent) {
            if event.modifierFlags.contains(.option) || event.modifierFlags.contains(.command) {
                let step = Float(event.scrollingDeltaY) * (event.hasPreciseScrollingDeltas ? 0.008 : 0.06)
                if (coordinator?.parent.zoomScale ?? 1.0) > 1.005 || abs(step) > 0.0001 {
                    resignTextFieldFocusIfNeeded()
                }
                coordinator?.applyExponentialZoom(
                    exponentDelta: step,
                    anchorNDC: cursorNDC(for: event),
                    in: self
                )
            } else {
                let scale: Float = event.hasPreciseScrollingDeltas ? 1.0 : 10.0
                let deltaPointsX = Float(event.scrollingDeltaX) * scale
                let deltaPointsY = Float(event.scrollingDeltaY) * scale
                guard abs(deltaPointsX) >= 0.01 || abs(deltaPointsY) >= 0.01 else { return }

                if (coordinator?.parent.zoomScale ?? 1.0) > 1.005 {
                    resignTextFieldFocusIfNeeded()
                }
                let w = max(Float(bounds.width), 1)
                let h = max(Float(bounds.height), 1)
                coordinator?.applyPanDelta(
                    dx: deltaPointsX * 2.0 / w,
                    dy: -deltaPointsY * 2.0 / h,
                    in: self
                )
            }
        }

        /// Handles primary mouse-down events for cursor-anchored double-click 1:1 loupe toggling
        /// and drag panning.
        ///
        /// Resigns active text-field focus (`NSText` / `NSTextView`, such as `NSSearchField`'s field
        /// editor after `⌘F` search) before processing canvas gestures per Apple's Human Interface
        /// Guidelines (https://developer.apple.com/design/human-interface-guidelines) so arrow-key
        /// photo navigation responds immediately after clicking the Loupe canvas.
        ///
        /// Args:
        ///   event: AppKit mouse-down event delivered to the Metal viewport.
        public override func mouseDown(with event: NSEvent) {
            resignTextFieldFocusIfNeeded()
            if event.clickCount == 2 {
                coordinator?.handleDoubleClick(anchorNDC: cursorNDC(for: event), in: self)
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

        /// Applies a cursor-anchored exponential magnification delta, clamps pan offsets, warms
        /// full-sensor RAW demosaicing early, and triggers an immediate ProMotion 120 Hz Metal
        /// redraw on the current event tick.
        ///
        /// Designed per Apple's Human Interface Guidelines
        /// (https://developer.apple.com/design/human-interface-guidelines) for responsive,
        /// non-inverting pinch and modifier-scroll zoom on macOS photo canvases.
        ///
        /// Args:
        ///   exponentDelta: Signed exponential zoom step clamped to `[-1.2, 1.2]`.
        ///   anchorNDC: Pointer position in clamped `[-1, 1]²` NDC (`+X` right, `+Y` up) kept
        ///     stationary during magnification.
        ///   view: Target `MTKView` whose drawable receives an immediate `needsDisplay` schedule.
        ///
        /// Note:
        ///   Triggers `onHighZoomRequested` once `nextZoom >= 1.12` so full-sensor `1:1` RAW
        ///   promotion begins as soon as the user starts pinching in.
        func applyExponentialZoom(
            exponentDelta: Float,
            anchorNDC: SIMD2<Float> = .zero,
            in view: MTKView
        ) {
            // Exponential zoom `oldZoom * exp(delta)` prevents negative inversion on fast flicks.
            let oldZoom = max(parent.zoomScale, 1.0)
            let oldPan = parent.panOffset
            let clampedDelta = max(-1.2, min(1.2, exponentDelta))
            let nextZoom = max(1.0, min(16.0, oldZoom * exp(clampedDelta)))
            let fitScale = computeFitScale(in: view)
            let ratio = nextZoom / oldZoom
            let rawPan = anchorNDC - (anchorNDC - oldPan) * ratio
            parent.zoomScale = nextZoom
            parent.panOffset = (nextZoom <= 1.005)
                ? .zero
                : clampPan(rawPan, zoom: nextZoom, fitScale: fitScale)
            view.needsDisplay = true

            if nextZoom >= 1.12 {
                parent.onHighZoomRequested()
            }
        }

        /// Applies an NDC pan delta clamped to the visible image bounds and schedules an
        /// immediate ProMotion 120 Hz Metal redraw without waiting for SwiftUI `updateNSView`.
        ///
        /// Designed per Apple's Human Interface Guidelines
        /// (https://developer.apple.com/design/human-interface-guidelines) for smooth two-finger
        /// trackpad panning with inertial momentum and drag panning on zoomed media canvases.
        ///
        /// Args:
        ///   dx: Horizontal pan delta in normalized device coordinates.
        ///   dy: Vertical pan delta in normalized device coordinates.
        ///   view: Target `MTKView` whose drawable receives an immediate `needsDisplay` schedule.
        func applyPanDelta(dx: Float, dy: Float, in view: MTKView) {
            guard parent.zoomScale > 1.005 else {
                if parent.panOffset != .zero {
                    parent.panOffset = .zero
                    view.needsDisplay = true
                }
                return
            }
            let fitScale = computeFitScale(in: view)
            let candidate = SIMD2<Float>(parent.panOffset.x + dx, parent.panOffset.y + dy)
            let clamped = clampPan(candidate, zoom: parent.zoomScale, fitScale: fitScale)
            parent.panOffset = clamped
            view.needsDisplay = true
        }

        /// Toggles between Fit and true `1:1` (`100%`) magnification, anchoring `panOffset` onto
        /// `anchorNDC` when zooming in so the clicked image pixel remains under the cursor.
        ///
        /// Follows Apple's Human Interface Guidelines
        /// (https://developer.apple.com/design/human-interface-guidelines) for direct-manipulation
        /// loupe inspection on macOS photo canvases.
        ///
        /// Args:
        ///   anchorNDC: Pointer position in clamped `[-1, 1]²` NDC (`+X` right, `+Y` up).
        ///   view: Target `MTKView` whose drawable receives an immediate `needsDisplay` schedule.
        ///
        /// Note:
        ///   When toggling back to Fit from a zoomed state, `parent.onDoubleClick()` resets
        ///   `panOffset` to `.zero` without re-applying an anchor offset.
        func handleDoubleClick(anchorNDC: SIMD2<Float> = .zero, in view: MTKView) {
            let oldZoom = max(parent.zoomScale, 1.0)
            let oldPan = parent.panOffset
            parent.onDoubleClick()
            if oldZoom <= 1.05 && parent.zoomScale > 1.05 {
                let ratio = parent.zoomScale / oldZoom
                let anchored = anchorNDC - (anchorNDC - oldPan) * ratio
                parent.panOffset = clampPan(
                    anchored,
                    zoom: parent.zoomScale,
                    fitScale: computeFitScale(in: view)
                )
            }
            view.needsDisplay = true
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
