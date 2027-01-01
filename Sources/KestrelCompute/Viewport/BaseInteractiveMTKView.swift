import AppKit
import MetalKit
import simd

/// Shared `@MainActor` gesture-receiver protocol implemented by both single-texture and tiled
/// Metal viewport coordinators.
@MainActor
internal protocol InteractiveViewportCoordinator: AnyObject {
    /// Current effective magnification factor (`1.0` = Aspect-Fit).
    var interactiveZoomScale: Float { get }

    /// Applies a cursor-anchored exponential zoom step.
    ///
    /// Args:
    ///   exponentDelta: Signed exponential zoom increment.
    ///   anchorNDC: Pointer position in clamped `[-1, 1]²` Metal NDC space.
    ///   view: Target `MTKView`.
    func applyExponentialZoom(exponentDelta: Float, anchorNDC: SIMD2<Float>, in view: MTKView)

    /// Applies a clamped NDC pan delta.
    ///
    /// Args:
    ///   dx: Horizontal NDC pan delta.
    ///   dy: Vertical NDC pan delta.
    ///   view: Target `MTKView`.
    func applyPanDelta(dx: Float, dy: Float, in view: MTKView)

    /// Toggles cursor-anchored `Fit <-> 1:1` magnification on double-click.
    ///
    /// Args:
    ///   anchorNDC: Pointer position in clamped `[-1, 1]²` Metal NDC space.
    ///   view: Target `MTKView`.
    func handleDoubleClick(anchorNDC: SIMD2<Float>, in view: MTKView)
}

/// Base `MTKView` subclass shared by `MetalImageViewport.InteractiveMTKView` and
/// `MetalTiledImageViewport.InteractiveTiledMTKView`.
///
/// Implements positive backing-pixel `drawableSize` synchronization, text-field focus resignation,
/// clamped NDC pointer mapping, cursor-anchored pinch/modifier-scroll exponential zoom, 120 Hz
/// trackpad & drag panning, and double-click `Fit <-> 1:1` toggling per Apple's Human Interface
/// Guidelines (`https://developer.apple.com/design/human-interface-guidelines`).
open class BaseInteractiveMTKView: MTKView {
    internal weak var interactiveCoordinator: (any InteractiveViewportCoordinator)?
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
    /// editor after `⌘F` search) so pointer and trackpad gestures return keyboard focus to browsing.
    private func resignTextFieldFocusIfNeeded() {
        if let responder = window?.firstResponder,
           responder is NSText || responder is NSTextView {
            window?.makeFirstResponder(nil)
        }
    }

    /// Converts an AppKit event's window location into clamped normalized device coordinates
    /// (`[-1, 1]²`, `+X` right, `+Y` up) for cursor-anchored zoom gestures.
    ///
    /// Args:
    ///   event: AppKit input event (`magnify`, `scrollWheel`, or `mouseDown`).
    ///
    /// Returns:
    ///   Clamped pointer position in `[-1, 1]²` NDC, or `.zero` when view bounds are degenerate.
    public func cursorNDC(for event: NSEvent) -> SIMD2<Float> {
        guard bounds.width >= 1.0, bounds.height >= 1.0 else { return .zero }
        let local = convert(event.locationInWindow, from: nil)
        let rawNDC = SIMD2<Float>(
            (Float(local.x - bounds.origin.x) / max(Float(bounds.width), 1.0)) * 2.0 - 1.0,
            (Float(local.y - bounds.origin.y) / max(Float(bounds.height), 1.0)) * 2.0 - 1.0
        )
        return simd_clamp(rawNDC, SIMD2<Float>(repeating: -1.0), SIMD2<Float>(repeating: 1.0))
    }

    /// Handles cursor-anchored trackpad pinch magnification gestures.
    public override func magnify(with event: NSEvent) {
        resignTextFieldFocusIfNeeded()
        interactiveCoordinator?.applyExponentialZoom(
            exponentDelta: Float(event.magnification),
            anchorNDC: cursorNDC(for: event),
            in: self
        )
    }

    /// Handles `⌥`/`⌘` + scroll cursor-anchored exponential zoom and 120 Hz two-finger trackpad panning.
    public override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.option) || event.modifierFlags.contains(.command) {
            let step = Float(event.scrollingDeltaY) * (event.hasPreciseScrollingDeltas ? 0.008 : 0.06)
            if (interactiveCoordinator?.interactiveZoomScale ?? 1.0) > 1.005 || abs(step) > 0.0001 {
                resignTextFieldFocusIfNeeded()
            }
            interactiveCoordinator?.applyExponentialZoom(
                exponentDelta: step,
                anchorNDC: cursorNDC(for: event),
                in: self
            )
        } else {
            let scale: Float = event.hasPreciseScrollingDeltas ? 1.0 : 10.0
            let deltaPointsX = Float(event.scrollingDeltaX) * scale
            let deltaPointsY = Float(event.scrollingDeltaY) * scale
            guard abs(deltaPointsX) >= 0.01 || abs(deltaPointsY) >= 0.01 else { return }

            if (interactiveCoordinator?.interactiveZoomScale ?? 1.0) > 1.005 {
                resignTextFieldFocusIfNeeded()
            }
            let w = max(Float(bounds.width), 1.0)
            let h = max(Float(bounds.height), 1.0)
            interactiveCoordinator?.applyPanDelta(
                dx: deltaPointsX * 2.0 / w,
                dy: -deltaPointsY * 2.0 / h,
                in: self
            )
        }
    }

    /// Handles cursor-anchored double-click `Fit <-> 1:1` toggling and click-drag panning.
    public override func mouseDown(with event: NSEvent) {
        resignTextFieldFocusIfNeeded()
        if event.clickCount == 2 {
            interactiveCoordinator?.handleDoubleClick(anchorNDC: cursorNDC(for: event), in: self)
            lastDragPoint = nil
        } else {
            lastDragPoint = convert(event.locationInWindow, from: nil)
        }
    }

    /// Pans smoothly at 120 Hz while dragging across a zoomed canvas.
    public override func mouseDragged(with event: NSEvent) {
        let current = convert(event.locationInWindow, from: nil)
        if let prev = lastDragPoint {
            let w = max(Float(bounds.width), 1.0)
            let h = max(Float(bounds.height), 1.0)
            interactiveCoordinator?.applyPanDelta(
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
