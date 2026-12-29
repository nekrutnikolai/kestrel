import AppKit
import KestrelCompute
import Metal
import MetalKit
import SwiftUI
import simd

/// 120Hz Display P3 `MTKView` viewport for neutral-gray RAW inspection.
///
/// Designed per Apple's Human Interface Guidelines for macOS media/photo canvases
/// (https://developer.apple.com/design/human-interface-guidelines), supporting
/// pinch-to-zoom, trackpad/mouse pan, double-click 100% loupe toggle, and
/// real-time Metal Sobel focus peaking.
public struct MetalImageViewport: NSViewRepresentable {
    public let metalContext: MetalContext
    public let texture: MTLTexture?
    @Binding public var zoomScale: Float
    @Binding public var panOffset: SIMD2<Float>
    public let exposureEV: Float
    public let focusPeaking: Bool
    public let onDoubleClick: () -> Void

    public init(
        metalContext: MetalContext,
        texture: MTLTexture?,
        zoomScale: Binding<Float>,
        panOffset: Binding<SIMD2<Float>>,
        exposureEV: Float,
        focusPeaking: Bool,
        onDoubleClick: @escaping () -> Void
    ) {
        self.metalContext = metalContext
        self.texture = texture
        self._zoomScale = zoomScale
        self._panOffset = panOffset
        self.exposureEV = exposureEV
        self.focusPeaking = focusPeaking
        self.onDoubleClick = onDoubleClick
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    public func makeNSView(context: Context) -> InteractiveMTKView {
        let view = InteractiveMTKView(frame: .zero, device: metalContext.device)
        view.colorPixelFormat = .rgba16Float
        view.colorspace = metalContext.displayP3ColorSpace
        view.clearColor = MTLClearColor(red: 0.118, green: 0.118, blue: 0.125, alpha: 1.0)
        view.enableSetNeedsDisplay = true
        view.isPaused = true
        view.preferredFramesPerSecond = 120
        view.delegate = context.coordinator
        view.coordinator = context.coordinator
        return view
    }

    public func updateNSView(_ nsView: InteractiveMTKView, context: Context) {
        context.coordinator.parent = self
        nsView.needsDisplay = true
    }

    public final class InteractiveMTKView: MTKView {
        weak var coordinator: Coordinator?
        private var lastDragPoint: NSPoint?

        public override var acceptsFirstResponder: Bool { true }

        public override func magnify(with event: NSEvent) {
            coordinator?.applyZoomDelta(Float(event.magnification))
        }

        public override func scrollWheel(with event: NSEvent) {
            if event.modifierFlags.contains(.option) || event.modifierFlags.contains(.command) {
                coordinator?.applyZoomDelta(Float(event.scrollingDeltaY) * 0.01)
            } else {
                let w = max(Float(bounds.width), 1)
                let h = max(Float(bounds.height), 1)
                coordinator?.applyPanDelta(
                    dx: Float(event.scrollingDeltaX) * 2.0 / w,
                    dy: -Float(event.scrollingDeltaY) * 2.0 / h
                )
            }
        }

        public override func mouseDown(with event: NSEvent) {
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
                    dy: Float(current.y - prev.y) * 2.0 / h
                )
            }
            lastDragPoint = current
        }

        public override func mouseUp(with event: NSEvent) {
            lastDragPoint = nil
        }
    }

    @MainActor
    public final class Coordinator: NSObject, MTKViewDelegate {
        var parent: MetalImageViewport

        init(parent: MetalImageViewport) {
            self.parent = parent
        }

        func applyZoomDelta(_ delta: Float) {
            let next = max(0.5, min(12.0, parent.zoomScale * (1.0 + delta)))
            parent.zoomScale = next
            if next <= 1.01 {
                parent.panOffset = .zero
            }
        }

        func applyPanDelta(dx: Float, dy: Float) {
            guard parent.zoomScale > 1.01 else { return }
            let limit = max(0.0, parent.zoomScale - 1.0)
            let nx = max(-limit, min(limit, parent.panOffset.x + dx))
            let ny = max(-limit, min(limit, parent.panOffset.y + dy))
            parent.panOffset = SIMD2<Float>(nx, ny)
        }

        func handleDoubleClick() {
            parent.onDoubleClick()
        }

        public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
            view.needsDisplay = true
        }

        public func draw(in view: MTKView) {
            guard let drawable = view.currentDrawable,
                  let rpd = view.currentRenderPassDescriptor,
                  let commandBuffer = parent.metalContext.commandQueue.makeCommandBuffer(),
                  let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: rpd) else {
                return
            }

            if let tex = parent.texture {
                let viewW = max(Float(view.drawableSize.width), 1)
                let viewH = max(Float(view.drawableSize.height), 1)
                let viewAspect = viewW / viewH
                let imgAspect = Float(tex.width) / max(Float(tex.height), 1)

                var fitScale = SIMD2<Float>(1, 1)
                if imgAspect > viewAspect {
                    fitScale.y = viewAspect / imgAspect
                } else {
                    fitScale.x = imgAspect / viewAspect
                }

                var uniforms = ViewportUniforms(
                    scale: fitScale * parent.zoomScale,
                    pan: parent.panOffset,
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
