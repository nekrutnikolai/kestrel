import CoreGraphics
import KestrelCore
import SwiftUI
import simd

/// Decoupled SwiftUI viewport rendering seam allowing `KestrelUI` to present 120Hz Metal frames
/// without importing `Metal`, `MetalKit`, or `KestrelCompute`.
@MainActor
public protocol ViewportSurfaceProvider: Sendable {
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
}

/// Pure-SwiftUI fallback viewport surface used in SwiftUI Previews, headless tests, and non-Metal VMs.
public struct FallbackViewportSurfaceProvider: ViewportSurfaceProvider {
    nonisolated public init() {}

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
                            .scaleEffect(CGFloat(zoomScale.wrappedValue))
                            .padding(16)
                            .onTapGesture(count: 2, perform: onDoubleClick)
                            .accessibilityLabel(accessibilityDescription)
                    }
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
