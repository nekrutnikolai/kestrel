import CoreGraphics
import KestrelCore
import SwiftUI
import simd

/// Decoupled SwiftUI viewport rendering seam allowing `KestrelUI` to present 120Hz Metal frames
/// without importing `Metal`, `MetalKit`, or `KestrelCompute`.
@MainActor
public protocol ViewportSurfaceProvider: Sendable {
    /// Builds a SwiftUI viewport surface displaying the active GPU `RenderedFrame` or fallback `CGImage`.
    ///
    /// Args:
    ///   frame: Opaque GPU texture or rendered image handle for the selected photo, or `nil` while loading.
    ///   fallbackImage: Optional CoreGraphics thumbnail preview displayed until `frame` is ready.
    ///   zoomScale: Two-way binding controlling viewport magnification (`1.0` = Aspect-Fit).
    ///   panOffset: Two-way binding controlling normalized `[-1, 1]` viewport pan translation.
    ///   drawableSize: Two-way binding reporting the live viewport geometry in points.
    ///   exposureEV: Non-destructive exposure preview offset in stops (`EV`).
    ///   focusPeaking: Whether high-frequency edge focus peaking overlay is enabled.
    ///   accessibilityDescription: VoiceOver accessibility label describing the displayed photo.
    ///   onDoubleClick: Callback invoked when the user double-clicks the canvas (`Fit <-> 1:1`).
    ///   onHighZoomRequested: Callback invoked when zoom exceeds `1.5x` to request `1:1` full-sensor decode.
    ///
    /// Returns:
    ///   Type-erased SwiftUI `AnyView` hosting the interactive viewport surface.
    func makeViewport(
        frame: RenderedFrame?,
        fallbackImage: CGImage?,
        zoomScale: Binding<Float>,
        panOffset: Binding<SIMD2<Float>>,
        drawableSize: Binding<CGSize>,
        exposureEV: Float,
        focusPeaking: Bool,
        accessibilityDescription: String,
        onDoubleClick: @escaping () -> Void,
        onHighZoomRequested: @escaping () -> Void
    ) -> AnyView

    /// Builds a 120 Hz tiled GPU viewport surface for deep-zoom panoramas (or single-image GPU
    /// inspection when `pyramidDirectory` / `manifest` are `nil`).
    ///
    /// Args:
    ///   pyramidDirectory: Disk directory containing `manifest.json` and `tiles/L<level>/<col>_<row>.jpg`.
    ///   manifest: Parsed `PanoramaTilePyramidManifest` describing full native dimensions and mip levels.
    ///   fallbackImage: CoreAnimation-safe base preview `CGImage` drawn instantly behind streaming tiles
    ///     (or alone when no pyramid is supplied, e.g., for the Alignment & Seams diagnostic map).
    ///   zoomScale: Two-way binding controlling viewport magnification (`1.0` = Aspect-Fit).
    ///   panOffset: Two-way binding controlling normalized `[-maxPan, maxPan]` pan offset.
    ///   drawableSize: Two-way binding reporting physical backing-pixel size of the viewport.
    ///   exposureEV: Linear exposure adjustment in stops (`EV`).
    ///   focusPeaking: Whether high-frequency edge focus peaking is enabled.
    ///   accessibilityDescription: VoiceOver accessibility label describing the displayed image.
    ///   onDoubleClick: Callback toggled on double-click (`Fit <-> true 1:1 native panorama resolution`).
    ///
    /// Returns:
    ///   Type-erased SwiftUI `AnyView` hosting the interactive tiled GPU viewport surface.
    func makeTiledViewport(
        pyramidDirectory: URL?,
        manifest: PanoramaTilePyramidManifest?,
        fallbackImage: CGImage?,
        zoomScale: Binding<Float>,
        panOffset: Binding<SIMD2<Float>>,
        drawableSize: Binding<CGSize>,
        exposureEV: Float,
        focusPeaking: Bool,
        accessibilityDescription: String,
        onDoubleClick: @escaping () -> Void
    ) -> AnyView
}

public extension ViewportSurfaceProvider {
    /// Default fallback delegating tiled viewports to `makeViewport` with `fallbackImage`.
    func makeTiledViewport(
        pyramidDirectory: URL?,
        manifest: PanoramaTilePyramidManifest?,
        fallbackImage: CGImage?,
        zoomScale: Binding<Float>,
        panOffset: Binding<SIMD2<Float>>,
        drawableSize: Binding<CGSize>,
        exposureEV: Float,
        focusPeaking: Bool,
        accessibilityDescription: String,
        onDoubleClick: @escaping () -> Void
    ) -> AnyView {
        _ = (pyramidDirectory, manifest)
        return makeViewport(
            frame: nil,
            fallbackImage: fallbackImage,
            zoomScale: zoomScale,
            panOffset: panOffset,
            drawableSize: drawableSize,
            exposureEV: exposureEV,
            focusPeaking: focusPeaking,
            accessibilityDescription: accessibilityDescription,
            onDoubleClick: onDoubleClick,
            onHighZoomRequested: {}
        )
    }
}

/// Pure-SwiftUI fallback viewport surface used in SwiftUI Previews, headless tests, and non-Metal VMs.
public struct FallbackViewportSurfaceProvider: ViewportSurfaceProvider {
    nonisolated public init() {}

    /// Builds a pure-SwiftUI CoreGraphics viewport surface for previews, tests, and non-Metal environments.
    ///
    /// Args:
    ///   frame: Opaque rendered frame whose `previewCGImage` is used when `fallbackImage` is `nil`.
    ///   fallbackImage: Optional CoreGraphics preview image rendered at aspect-fit geometry.
    ///   zoomScale: Two-way binding controlling viewport magnification (`1.0` = Aspect-Fit).
    ///   panOffset: Two-way binding controlling normalized pan offset.
    ///   drawableSize: Two-way binding reporting the live `GeometryReader` canvas size.
    ///   exposureEV: Exposure preview offset in stops (ignored by fallback surface).
    ///   focusPeaking: Whether focus peaking is active (ignored by fallback surface).
    ///   accessibilityDescription: VoiceOver accessibility label attached to the rendered image.
    ///   onDoubleClick: Callback invoked when the user double-clicks the image.
    ///   onHighZoomRequested: Callback invoked when full-sensor resolution is requested.
    ///
    /// Returns:
    ///   Type-erased SwiftUI `AnyView` rendering the fallback image without animations.
    public func makeViewport(
        frame: RenderedFrame?,
        fallbackImage: CGImage?,
        zoomScale: Binding<Float>,
        panOffset: Binding<SIMD2<Float>>,
        drawableSize: Binding<CGSize>,
        exposureEV: Float,
        focusPeaking: Bool,
        accessibilityDescription: String,
        onDoubleClick: @escaping () -> Void,
        onHighZoomRequested: @escaping () -> Void
    ) -> AnyView {
        let resolvedImage: CGImage? = fallbackImage ?? frame?.previewCGImage
        return AnyView(
            GeometryReader { geo in
                ZStack {
                    Color(red: 0.118, green: 0.118, blue: 0.125)
                    if let cgImage = resolvedImage {
                        Image(decorative: cgImage, scale: 1.0)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .scaleEffect(CGFloat(zoomScale.wrappedValue))
                            .onTapGesture(count: 2, perform: onDoubleClick)
                            .accessibilityLabel(accessibilityDescription)
                    }
                }
                .transaction { tx in
                    tx.disablesAnimations = true
                    tx.animation = nil
                }
                .onAppear {
                    if geo.size.width > 0 && geo.size.height > 0 {
                        drawableSize.wrappedValue = geo.size
                    }
                }
                .onChange(of: geo.size) { _, newSize in
                    if newSize.width > 0 && newSize.height > 0 {
                        drawableSize.wrappedValue = newSize
                    }
                }
            }
        )
    }
}
