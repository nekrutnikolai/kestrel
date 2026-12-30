import CoreGraphics
import CoreImage
import Foundation
import KestrelCompute
import KestrelCore
import KestrelML
import KestrelPhotos
import KestrelUI
import Metal
import SwiftUI
import simd

/// Composition-root factory wiring all live Apple Silicon Metal, Vision/BioCLIP Core ML,
/// WAL SQLite, and PhotoKit engines into `KestrelCore`'s decoupled service contracts.
enum LiveServicesFactory {
    static func buildAsync() async -> (services: KestrelServices, viewport: any ViewportSurfaceProvider) {
        let metalContext = try? await MetalContext.createAsync()
        let photosService = PhotosLibraryService()
        let rawDecoder = AppleRAWDecoder()
        let visionAnalyzer = VisionAnalyzer()

        let photoSource = LivePhotoSourceAdapter(photosService: photosService, rawDecoder: rawDecoder)
        let imageRenderer = LiveImageRenderAdapter(
            metalContext: metalContext,
            rawDecoder: rawDecoder,
            photosService: photosService
        )

        // Unified asset-to-CGImage loader supporting BOTH local RAW files and PhotoKit library assets
        // for Focus Stacking and Panorama Stitching, preserving 16-bit Display P3 CIRAWFilter output.
        let unifiedCGImageLoader: @Sendable (PhotoAsset, Int?) async throws -> CGImage = { asset, maxDim in
            let targetMax = maxDim ?? 4096
            switch asset.origin {
            case let .localFile(url):
                if asset.metadata.isRAW || EXIFExtractor.isRAWURL(url) {
                    return try await Self.decodeRAWURLTo16BitCGImage(
                        url: url,
                        targetMax: targetMax,
                        metalContext: metalContext,
                        rawDecoder: rawDecoder
                    )
                }
                return try await rawDecoder.decodePreview(from: url, maxPixelSize: targetMax)
            case let .photoLibrary(localID):
                let payload = try await photosService.loadOriginalPayload(localIdentifier: localID)
                defer {
                    if case let .rawFile(tempURL, _, _, _) = payload {
                        try? FileManager.default.removeItem(at: tempURL)
                    }
                }
                switch payload {
                case let .rawFile(tempURL, _, _, _):
                    return try await Self.decodeRAWURLTo16BitCGImage(
                        url: tempURL,
                        targetMax: targetMax,
                        metalContext: metalContext,
                        rawDecoder: rawDecoder
                    )
                case let .imageData(data, _, isRAW, uti, orientation, _):
                    if isRAW {
                        return try await Self.decodeRAWDataTo16BitCGImage(
                            data: data,
                            identifierHint: uti,
                            orientation: orientation,
                            targetMax: targetMax,
                            metalContext: metalContext,
                            rawDecoder: rawDecoder
                        )
                    }
                    return try await rawDecoder.decodePreview(from: data, maxPixelSize: targetMax)
                }
            }
        }

        let grouper = MultiSignalGroupingService(visionAnalyzer: visionAnalyzer)
        let focusStacker = MetalFocusStackService(
            metalContext: metalContext,
            rawDecoder: rawDecoder,
            sliceLoader: unifiedCGImageLoader
        )
        let panoramaStitcher = MetalPanoramaService(
            metalContext: metalContext,
            imageLoader: unifiedCGImageLoader
        )
        let speciesID = LiveSpeciesIDService()
        let exporter = PhotoKitLibraryExportService()

        let services = KestrelServices(
            photoSource: photoSource,
            imageRenderer: imageRenderer,
            grouper: grouper,
            focusStacker: focusStacker,
            panoramaStitcher: panoramaStitcher,
            speciesID: speciesID,
            exporter: exporter,
            catalogProvider: {
                try await Task.detached(priority: .userInitiated) {
                    let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                        ?? FileManager.default.temporaryDirectory
                    let dbURL = appSupport.appendingPathComponent("Kestrel/catalog.sqlite")
                    return try SidecarCatalog(databaseURL: dbURL)
                }.value
            }
        )

        let viewport: any ViewportSurfaceProvider
        if let metalContext {
            viewport = LiveMetalViewportProvider(metalContext: metalContext)
        } else {
            viewport = FallbackViewportSurfaceProvider()
        }
        return (services, viewport)
    }

    /// Demosaics a local camera RAW URL via `CIRAWFilter` into a 16-bit Display P3 `CGImage`,
    /// falling back to `AppleRAWDecoder.decodePreview` only if `CIRAWFilter` cannot open the format.
    ///
    /// Args:
    ///   url: Local RAW file URL (original file or temporary PhotoKit streamed file).
    ///   targetMax: Longest-edge working pixel cap used to compute `CIRAWFilter.scaleFactor`.
    ///   metalContext: Optional shared `MetalContext` providing GPU `CIContext` and Display P3 color space.
    ///   rawDecoder: Fallback preview decoder if `CIRAWFilter` fails.
    ///
    /// Returns:
    ///   Orientation-corrected 16-bit Display P3 `CGImage` (or fallback preview `CGImage`).
    private static func decodeRAWURLTo16BitCGImage(
        url: URL,
        targetMax: Int,
        metalContext: MetalContext?,
        rawDecoder: AppleRAWDecoder
    ) async throws -> CGImage {
        try Task.checkCancellation()
        let rendered: CGImage? = try await Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            guard let rawFilter = CIRAWFilter(imageURL: url) else { return nil }
            return Self.renderRAWFilterTo16BitCGImage(
                rawFilter,
                orientation: nil,
                targetMax: targetMax,
                metalContext: metalContext
            )
        }.value

        if let rendered {
            return rendered
        }
        return try await rawDecoder.decodePreview(from: url, maxPixelSize: targetMax)
    }

    /// Demosaics in-memory camera RAW bytes via `CIRAWFilter` into a 16-bit Display P3 `CGImage`,
    /// falling back to `AppleRAWDecoder.decodePreview` only if `CIRAWFilter` cannot open the payload.
    ///
    /// Args:
    ///   data: Original RAW payload bytes.
    ///   identifierHint: Optional Uniform Type Identifier string assisting RAW format detection.
    ///   orientation: Display orientation reported by PhotoKit.
    ///   targetMax: Longest-edge working pixel cap used to compute `CIRAWFilter.scaleFactor`.
    ///   metalContext: Optional shared `MetalContext` providing GPU `CIContext` and Display P3 color space.
    ///   rawDecoder: Fallback preview decoder if `CIRAWFilter` fails.
    ///
    /// Returns:
    ///   Orientation-corrected 16-bit Display P3 `CGImage` (or fallback preview `CGImage`).
    private static func decodeRAWDataTo16BitCGImage(
        data: Data,
        identifierHint: String?,
        orientation: CGImagePropertyOrientation,
        targetMax: Int,
        metalContext: MetalContext?,
        rawDecoder: AppleRAWDecoder
    ) async throws -> CGImage {
        try Task.checkCancellation()
        let rendered: CGImage? = try await Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            guard let rawFilter = CIRAWFilter(imageData: data, identifierHint: identifierHint) else { return nil }
            return Self.renderRAWFilterTo16BitCGImage(
                rawFilter,
                orientation: orientation,
                targetMax: targetMax,
                metalContext: metalContext
            )
        }.value

        if let rendered {
            return rendered
        }
        return try await rawDecoder.decodePreview(from: data, maxPixelSize: targetMax)
    }

    private static func renderRAWFilterTo16BitCGImage(
        _ rawFilter: CIRAWFilter,
        orientation: CGImagePropertyOrientation?,
        targetMax: Int,
        metalContext: MetalContext?
    ) -> CGImage? {
        rawFilter.isDraftModeEnabled = false
        if targetMax > 0 {
            let native = rawFilter.nativeSize
            let maxSide = max(native.width, native.height)
            if maxSide > CGFloat(targetMax) {
                rawFilter.scaleFactor = max(0.125, min(1.0, Float(CGFloat(targetMax) / maxSide)))
            } else {
                rawFilter.scaleFactor = 1.0
            }
        } else {
            rawFilter.scaleFactor = 1.0
        }

        guard var output = rawFilter.outputImage else { return nil }
        if let orientation, orientation != .up {
            output = output.oriented(orientation)
        }
        let origin = output.extent.origin
        if origin != .zero {
            output = output.transformed(by: CGAffineTransform(translationX: -origin.x, y: -origin.y))
        }
        if targetMax > 0 {
            let maxSide = max(output.extent.width, output.extent.height)
            if maxSide > CGFloat(targetMax) {
                let scale = CGFloat(targetMax) / maxSide
                output = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            }
        }

        let displayP3 = metalContext?.displayP3ColorSpace
            ?? CGColorSpace(name: CGColorSpace.displayP3)
            ?? CGColorSpaceCreateDeviceRGB()
        let ciContext = metalContext?.ciContext ?? CIContext(options: [
            .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3) ?? displayP3,
            .outputColorSpace: displayP3,
            .cacheIntermediates: false
        ])
        return ciContext.createCGImage(
            output,
            from: output.extent.integral,
            format: .RGBA16,
            colorSpace: displayP3
        )
    }
}

/// Bridges `MetalImageViewport` (`KestrelCompute`) into `KestrelUI`'s `ViewportSurfaceProvider`.
struct LiveMetalViewportProvider: ViewportSurfaceProvider {
    let metalContext: MetalContext

    nonisolated init(metalContext: MetalContext) {
        self.metalContext = metalContext
    }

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
    ) -> AnyView {
        let mtlTexture = frame?.backendObject as? MTLTexture
        let transientCG = (mtlTexture == nil) ? (fallbackImage ?? frame?.previewCGImage) : nil

        // Keep `MetalImageViewport` (`InteractiveMTKView`) permanently mounted across frame transitions
        // at exact 0pt full-bleed aspect-fit geometry so switching photos never tears down the NSView
        // and never triggers padding/scale jumps or cross-fade animations.
        return AnyView(
            ZStack {
                MetalImageViewport(
                    metalContext: metalContext,
                    texture: mtlTexture,
                    zoomScale: zoomScale,
                    panOffset: panOffset,
                    drawableSize: drawableSize,
                    exposureEV: exposureEV,
                    focusPeaking: focusPeaking,
                    accessibilityDescription: accessibilityDescription,
                    onDoubleClick: onDoubleClick,
                    onHighZoomRequested: onHighZoomRequested
                )

                if let cgImage = transientCG {
                    Image(decorative: cgImage, scale: 1.0)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .scaleEffect(CGFloat(zoomScale.wrappedValue))
                        .allowsHitTesting(false)
                }
            }
            .transaction { tx in
                tx.disablesAnimations = true
                tx.animation = nil
            }
        )
    }
}

/// Bridges `PhotosLibraryService` + `FolderScanner` + `AppleRAWDecoder` into `PhotoSourceService`.
struct LivePhotoSourceAdapter: PhotoSourceService {
    let photosService: PhotosLibraryService
    let rawDecoder: AppleRAWDecoder
    let folderScanner = FolderScanner(maxConcurrentFiles: 12)

    func currentAccessState() -> LibraryAccessState {
        mapAccess(photosService.currentAccessState())
    }

    func requestAccess() async -> LibraryAccessState {
        mapAccess(await photosService.requestAccess())
    }

    func fetchAlbums() async throws -> [LibraryAlbum] {
        let albums = try await photosService.fetchAlbums()
        return albums.map {
            LibraryAlbum(
                id: $0.id,
                title: $0.title,
                estimatedCount: $0.estimatedCount,
                isSmartAlbum: $0.isSmartAlbum,
                systemImage: $0.systemImage
            )
        }
    }

    func fetchAlbumAssets(albumID: String, limit: Int) async throws -> [PhotoAsset] {
        try await photosService.fetchAssets(inAlbumID: albumID, limit: limit)
    }

    func scanFolder(url: URL) async throws -> [PhotoAsset] {
        try await folderScanner.scan(folderURL: url)
    }

    func loadThumbnail(
        for asset: PhotoAsset,
        maxPixelSize: Int,
        fastFormat: Bool,
        allowNetworkAccess: Bool
    ) async throws -> CGImage {
        switch asset.origin {
        case let .localFile(url):
            return try await rawDecoder.decodePreview(from: url, maxPixelSize: maxPixelSize)
        case let .photoLibrary(localID):
            let size = CGSize(width: maxPixelSize, height: maxPixelSize)
            return try await photosService.loadThumbnail(
                localIdentifier: localID,
                targetSize: size,
                fastFormat: fastFormat,
                allowNetworkAccess: allowNetworkAccess
            )
        }
    }

    private func mapAccess(_ s: PhotosAccessState) -> LibraryAccessState {
        switch s {
        case .notDetermined: return .notDetermined
        case .authorized: return .authorized
        case .limited: return .limited
        case .denied: return .denied
        case .restricted: return .restricted
        }
    }
}

/// Bridges `AppleRAWDecoder` + `TextureCache` + `PhotosLibraryService` into `ImageRenderService`.
final class LiveImageRenderAdapter: ImageRenderService, @unchecked Sendable {
    let metalContext: MetalContext?
    let rawDecoder: AppleRAWDecoder
    let photosService: PhotosLibraryService
    let textureCache: TextureCache

    init(metalContext: MetalContext?, rawDecoder: AppleRAWDecoder, photosService: PhotosLibraryService) {
        self.metalContext = metalContext
        self.rawDecoder = rawDecoder
        self.photosService = photosService
        if let device = metalContext?.device {
            self.textureCache = TextureCache(device: device)
        } else {
            self.textureCache = TextureCache(maxBytes: 256 * 1024 * 1024)
        }
    }

    func isHardwareAccelerated() -> Bool {
        metalContext != nil
    }

    func uploadPreview(_ cgImage: CGImage) async throws -> RenderedFrame {
        if let metalContext {
            let tex = try await rawDecoder.upload(cgImage: cgImage, metalContext: metalContext)
            return RenderedFrame(backendObject: tex.texture, previewCGImage: cgImage, pixelWidth: tex.width, pixelHeight: tex.height, isFullSensor: false)
        }
        return RenderedFrame(backendObject: cgImage, previewCGImage: cgImage, pixelWidth: cgImage.width, pixelHeight: cgImage.height, isFullSensor: false)
    }

    func decodeFrame(
        for asset: PhotoAsset,
        fullSensor: Bool,
        onDownloadProgress: (@Sendable (Double) -> Void)?
    ) async throws -> (frame: RenderedFrame, updatedMetadata: EXIFMetadata?, resolvedFilename: String?) {
        let cacheKey = fullSensor ? "\(asset.id)#full" : "\(asset.id)#4k"
        let maxDim: Int? = fullSensor ? nil : 4096

        if metalContext != nil, let cached = textureCache.texture(for: cacheKey) {
            let frame = RenderedFrame(
                backendObject: cached.texture,
                pixelWidth: cached.width,
                pixelHeight: cached.height,
                isFullSensor: fullSensor
            )
            return (frame, nil, nil)
        }

        switch asset.origin {
        case let .localFile(url):
            if let metalContext {
                let tex = try await rawDecoder.decodeGPU(from: url, maxDimension: maxDim, metalContext: metalContext)
                textureCache.insert(tex, for: cacheKey)
                return (RenderedFrame(backendObject: tex.texture, pixelWidth: tex.width, pixelHeight: tex.height, isFullSensor: fullSensor), nil, nil)
            } else {
                let cg = try await rawDecoder.decodePreview(from: url, maxPixelSize: maxDim ?? 4096)
                return (RenderedFrame(backendObject: cg, previewCGImage: cg, pixelWidth: cg.width, pixelHeight: cg.height, isFullSensor: fullSensor), nil, nil)
            }

        case let .photoLibrary(localID):
            let payload = try await photosService.loadOriginalPayload(localIdentifier: localID, onProgress: onDownloadProgress)
            defer {
                if case let .rawFile(tempURL, _, _, _) = payload {
                    try? FileManager.default.removeItem(at: tempURL)
                }
            }

            if let metalContext {
                let tex: SendableTexture
                switch payload {
                case let .rawFile(tempURL, _, _, _):
                    tex = try await rawDecoder.decodeGPU(from: tempURL, maxDimension: maxDim, metalContext: metalContext)
                case let .imageData(data, _, isRAW, uti, orientation, _):
                    tex = try await rawDecoder.decodeGPU(
                        from: data,
                        isRAW: isRAW,
                        identifierHint: uti,
                        orientation: orientation,
                        maxDimension: maxDim,
                        metalContext: metalContext
                    )
                }
                textureCache.insert(tex, for: cacheKey)
                let frame = RenderedFrame(backendObject: tex.texture, pixelWidth: tex.width, pixelHeight: tex.height, isFullSensor: fullSensor)
                return (frame, payload.metadata, payload.filename)
            } else {
                let cg: CGImage
                switch payload {
                case let .rawFile(tempURL, _, _, _):
                    cg = try await rawDecoder.decodePreview(from: tempURL, maxPixelSize: maxDim ?? 4096)
                case let .imageData(data, _, _, _, _, _):
                    cg = try await rawDecoder.decodePreview(from: data, maxPixelSize: maxDim ?? 4096)
                }
                let frame = RenderedFrame(backendObject: cg, previewCGImage: cg, pixelWidth: cg.width, pixelHeight: cg.height, isFullSensor: fullSensor)
                return (frame, payload.metadata, payload.filename)
            }
        }
    }

    func clearCaches() {
        textureCache.removeAll()
    }
}
