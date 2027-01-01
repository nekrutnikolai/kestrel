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
import os
import simd

/// Composition-root factory wiring all live Apple Silicon Metal, Vision/BioCLIP Core ML,
/// WAL SQLite, and PhotoKit engines into `KestrelCore`'s decoupled service contracts.
enum LiveServicesFactory {
    /// Asynchronously constructs all live Apple Silicon backend services and the Metal viewport provider off `@MainActor`.
    ///
    /// Returns:
    ///   Tuple `(services, viewport)` containing the wired `KestrelServices` container and active `ViewportSurfaceProvider`.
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
        // for Focus Stacking (4096px working cap across 120-slice brackets) and Panorama Stitching
        // (`defaultMaxDimension: 0` = 100% full native sensor resolution streamed column-by-column).
        func makeCGImageLoader(defaultMaxDimension: Int) -> (@Sendable (PhotoAsset, Int?) async throws -> CGImage) {
            return { asset, maxDim in
                let targetMax = maxDim ?? defaultMaxDimension
                let fallbackPreviewMax = targetMax > 0 ? targetMax : 16_384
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
                    return try await rawDecoder.decodePreview(from: url, maxPixelSize: fallbackPreviewMax)
                case let .photoLibrary(localID):
                    // Computational Focus Stacking & Panorama Stitching always pull unadjusted original RAWs.
                    let payload = try await photosService.loadOriginalPayload(
                        localIdentifier: localID,
                        preferRenderedEdits: false
                    )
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
                        return try await rawDecoder.decodePreview(from: data, maxPixelSize: fallbackPreviewMax)
                    }
                }
            }
        }

        let focusStackLoader = makeCGImageLoader(defaultMaxDimension: 4096)
        let panoramaLoader = makeCGImageLoader(defaultMaxDimension: 0)

        let grouper = MultiSignalGroupingService(visionAnalyzer: visionAnalyzer)
        let focusStacker = MetalFocusStackService(
            metalContext: metalContext,
            rawDecoder: rawDecoder,
            sliceLoader: focusStackLoader
        )
        let panoramaStitcher = MetalPanoramaService(
            metalContext: metalContext,
            imageLoader: panoramaLoader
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
            try autoreleasepool {
                try Task.checkCancellation()
                guard let rawFilter = CIRAWFilter(imageURL: url) else { return nil }
                return Self.renderRAWFilterTo16BitCGImage(
                    rawFilter,
                    orientation: nil,
                    targetMax: targetMax,
                    metalContext: metalContext
                )
            }
        }.value

        if let rendered {
            return rendered
        }
        return try await rawDecoder.decodePreview(from: url, maxPixelSize: targetMax > 0 ? targetMax : 16_384)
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
            try autoreleasepool {
                try Task.checkCancellation()
                guard let rawFilter = CIRAWFilter(imageData: data, identifierHint: identifierHint) else { return nil }
                return Self.renderRAWFilterTo16BitCGImage(
                    rawFilter,
                    orientation: orientation,
                    targetMax: targetMax,
                    metalContext: metalContext
                )
            }
        }.value

        if let rendered {
            return rendered
        }
        return try await rawDecoder.decodePreview(from: data, maxPixelSize: targetMax > 0 ? targetMax : 16_384)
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
        // CRITICAL: `deferred: false` forces Core Image to eagerly demosaic and materialize all 16-bit
        // pixels before `makeCGImageLoader`'s `defer` block deletes the temporary PhotoKit RAW clone file.
        // Without `deferred: false`, `createCGImage` returns a lazy `CIImageProvider` on >4096px RAWs
        // (`8192×5464` .CR3 / `7728×5152` .RAF) that fails with ENOENT (`[0, 0, 0, 65535]` black pixels)
        // when `PanoramaTileBlender` later rasterizes the `CGImage` 1:1.
        let rendered = ciContext.createCGImage(
            output,
            from: output.extent.integral,
            format: .RGBA16,
            colorSpace: displayP3,
            deferred: false
        )
        if let metalContext {
            metalContext.clearCoreImageCaches()
        } else {
            ciContext.clearCaches()
        }
        return rendered
    }
}

/// Bridges `MetalImageViewport` (`KestrelCompute`) into `KestrelUI`'s `ViewportSurfaceProvider`.
struct LiveMetalViewportProvider: ViewportSurfaceProvider {
    let metalContext: MetalContext

    nonisolated init(metalContext: MetalContext) {
        self.metalContext = metalContext
    }

    /// Creates the permanent 120 Hz Metal viewport surface (with transient `CGImage` fallback when no GPU texture is bound).
    ///
    /// Args:
    ///   frame: Optional decoded `RenderedFrame` wrapping a Unified-Memory or private Display P3 `MTLTexture`.
    ///   fallbackImage: Optional `CGImage` fallback displayed only when `frame` does not hold an `MTLTexture`.
    ///   zoomScale: Two-way binding controlling viewport magnification (`1.0` = aspect-fit).
    ///   panOffset: Two-way binding controlling normalized NDC pan translation.
    ///   drawableSize: Two-way binding reporting physical backing-pixel dimensions of the `MTKView`.
    ///   exposureEV: Linear exposure compensation in EV stops.
    ///   focusPeaking: Whether high-frequency Sobel focus-peaking highlights are enabled.
    ///   accessibilityDescription: VoiceOver accessibility description for the active photo.
    ///   onDoubleClick: Callback invoked on double-click to toggle `1:1` actual-size zoom.
    ///   onHighZoomRequested: Callback invoked when magnification crosses the `1:1` full-sensor promotion threshold.
    ///
    /// Returns:
    ///   Type-erased SwiftUI `AnyView` hosting `MetalImageViewport`.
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

    /// Creates a 120 Hz Display P3 tiled GPU viewport for deep-zoom panoramas or single-image
    /// GPU inspection when `pyramidDirectory` / `manifest` are `nil`.
    ///
    /// Args:
    ///   pyramidDirectory: Root directory containing `manifest.json` and `tiles/L<level>/<col>_<row>.jpg`.
    ///   manifest: Parsed `PanoramaTilePyramidManifest` describing full native dimensions and mip levels.
    ///   fallbackImage: CoreAnimation-safe base preview `CGImage` drawn underneath streaming tiles.
    ///   zoomScale: Two-way binding controlling viewport magnification (`1.0` = Aspect-Fit).
    ///   panOffset: Two-way binding controlling normalized NDC pan offset.
    ///   drawableSize: Two-way binding reporting physical backing-pixel dimensions of the `MTKView`.
    ///   exposureEV: Linear exposure adjustment in stops (`EV`).
    ///   focusPeaking: Whether high-frequency edge focus peaking is enabled.
    ///   accessibilityDescription: VoiceOver accessibility label describing the displayed image.
    ///   onDoubleClick: Optional callback notified on double-click (`Fit <-> true 1:1 native panorama resolution`).
    ///
    /// Returns:
    ///   Type-erased SwiftUI `AnyView` hosting `MetalTiledImageViewport`.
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
        AnyView(
            MetalTiledImageViewport(
                metalContext: metalContext,
                pyramidDirectory: pyramidDirectory,
                manifest: manifest,
                fallbackImage: fallbackImage,
                zoomScale: zoomScale,
                panOffset: panOffset,
                drawableSize: drawableSize,
                exposureEV: exposureEV,
                focusPeaking: focusPeaking,
                accessibilityDescription: accessibilityDescription,
                onDoubleClick: onDoubleClick
            )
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

    func updatePreheatWindow(focused: [PhotoAsset], targetPixelSize: Int) {
        let localIDs = focused.compactMap(\.photoLibraryIdentifier)
        photosService.updatePreheatWindow(
            localIdentifiers: localIDs,
            targetPixelSize: targetPixelSize
        )
    }

    func prefetchGalleryAssets(_ assets: [PhotoAsset]) {
        let localIDs = assets.compactMap(\.photoLibraryIdentifier)
        guard !localIDs.isEmpty else { return }
        photosService.prefetchGalleryAssets(localIdentifiers: localIDs)
    }

    func loadOpticalMetadata(for asset: PhotoAsset) async -> EXIFMetadata? {
        switch asset.origin {
        case let .localFile(url):
            if asset.metadata.cameraModel != nil
                || asset.metadata.lensModel != nil
                || asset.metadata.focalLengthMM != nil {
                return asset.metadata
            }
            return await Task.detached(priority: .utility) {
                EXIFExtractor.extract(from: url)
            }.value
        case let .photoLibrary(localID):
            return await photosService.loadOpticalMetadata(localIdentifier: localID)
        }
    }

    /// Releases transient PhotoKit `PHAsset` proxies, active preheat windows, and APFS RAW ring-buffer files.
    func clearSourceCaches() {
        photosService.clearCaches()
    }

    /// Trims transient PhotoKit caches without wiping active gallery `PHAsset` lookup proxies during browsing.
    func trimTransientCaches(keepFocusedOnly: Bool) {
        photosService.trimTransientCaches(keepFocusedOnly: keepFocusedOnly)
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
    private let prefetchTasks = OSAllocatedUnfairLock<[String: Task<Void, Never>]>(initialState: [:])
    private let inFlightScrubTasks = OSAllocatedUnfairLock<[String: Task<RenderedFrame, Error>]>(initialState: [:])
    private let inFlightDecodeTasks = OSAllocatedUnfairLock<
        [String: Task<(frame: RenderedFrame, updatedMetadata: EXIFMetadata?, resolvedFilename: String?), Error>]
    >(initialState: [:])
    private let inFlightScrubNetworkFlags = OSAllocatedUnfairLock<[Task<RenderedFrame, Error>: Bool]>(initialState: [:])
    private let inFlightScrubWaiterCounts = OSAllocatedUnfairLock<[Task<RenderedFrame, Error>: Int]>(initialState: [:])
    private let inFlightDecodeWaiterCounts = OSAllocatedUnfairLock<
        [Task<(frame: RenderedFrame, updatedMetadata: EXIFMetadata?, resolvedFilename: String?), Error>: Int]
    >(initialState: [:])

    /// Creates a live Metal-backed image rendering and directional neighbor prefetch adapter.
    ///
    /// Args:
    ///   metalContext: Optional shared Apple Silicon `MetalContext` (`nil` falls back to CoreGraphics).
    ///   rawDecoder: Native `AppleRAWDecoder` for embedded RAW JPEG previews and 16-bit `CIRAWFilter` GPU demosaicing.
    ///   photosService: `PhotosLibraryService` for PhotoKit thumbnails and original RAW streaming.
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

    deinit {
        cancelAllInFlightWork()
    }

    func isHardwareAccelerated() -> Bool {
        metalContext != nil
    }

    /// Returns a thread-safe snapshot of live Apple Silicon Metal GPU and `TextureCache` telemetry.
    ///
    /// Surfaces hardware acceleration status and Unified Memory texture occupancy inside
    /// `Kestrel Help → System & Memory Diagnostics` per Apple's Human Interface Guidelines
    /// (`https://developer.apple.com/design/human-interface-guidelines`).
    ///
    /// Returns:
    ///   A `KestrelRenderDiagnostics` snapshot reflecting the active GPU device and resident cache metrics.
    public func renderDiagnostics() -> KestrelRenderDiagnostics {
        KestrelRenderDiagnostics(
            gpuDeviceName: metalContext?.device.name ?? "CoreGraphics CPU Fallback",
            isHardwareAccelerated: isHardwareAccelerated(),
            textureCacheBytes: textureCache.currentBytes,
            textureCacheMaxBytes: textureCache.maxByteLimit,
            textureCacheEntryCount: textureCache.count
        )
    }

    /// Synchronously probes `TextureCache` in `< 20 µs` across `#full`, `#4k`, and `#scrub` tiers.
    ///
    /// Args:
    ///   asset: Target `PhotoAsset` to look up.
    ///   minimumTier: Lowest acceptable `FrameQualityTier` for the caller.
    ///
    /// Returns:
    ///   Highest-tier cached `RenderedFrame` satisfying `tier >= minimumTier`, or `nil` on cache miss.
    func cachedFrame(for asset: PhotoAsset, minimumTier: FrameQualityTier) -> RenderedFrame? {
        guard metalContext != nil else { return nil }

        let candidates: [(key: String, tier: FrameQualityTier)] = [
            ("\(asset.id)#full", .fullSensor),
            ("\(asset.id)#4k", .working4K),
            ("\(asset.id)#scrub", .fastScrub)
        ]

        for candidate in candidates where candidate.tier >= minimumTier {
            if let hit = textureCache.texture(for: candidate.key) {
                return RenderedFrame(
                    backendObject: hit.texture,
                    pixelWidth: hit.width,
                    pixelHeight: hit.height,
                    isFullSensor: candidate.tier == .fullSensor,
                    tier: candidate.tier
                )
            }
        }
        return nil
    }

    /// Uploads a Tier 1 `CGImage` preview into a Display P3 `.bgra8Unorm` Unified-Memory `MTLTexture`.
    ///
    /// Args:
    ///   cgImage: Preview `CGImage` to upload.
    ///
    /// Returns:
    ///   `RenderedFrame` tagged with `tier: .thumbnail`.
    ///
    /// Throws:
    ///   `RAWDecodeError` if fallback GPU upload fails.
    func uploadPreview(_ cgImage: CGImage) async throws -> RenderedFrame {
        if let metalContext {
            if let fastTex = try? rawDecoder.uploadFastPreview(cgImage: cgImage, metalContext: metalContext) {
                return RenderedFrame(
                    backendObject: fastTex.texture,
                    previewCGImage: nil,
                    pixelWidth: fastTex.width,
                    pixelHeight: fastTex.height,
                    isFullSensor: false,
                    tier: .thumbnail
                )
            }
            let tex = try await rawDecoder.upload(cgImage: cgImage, metalContext: metalContext)
            return RenderedFrame(
                backendObject: tex.texture,
                previewCGImage: nil,
                pixelWidth: tex.width,
                pixelHeight: tex.height,
                isFullSensor: false,
                tier: .thumbnail
            )
        }
        return RenderedFrame(
            backendObject: cgImage,
            previewCGImage: cgImage,
            pixelWidth: cgImage.width,
            pixelHeight: cgImage.height,
            isFullSensor: false,
            tier: .thumbnail
        )
    }

    /// Decodes a fast (`< 8 ms`) Tier 1.5 embedded RAW JPEG or preheated PhotoKit preview into a
    /// Display P3 `.bgra8Unorm` Unified-Memory `MTLTexture` cached under `"\(asset.id)#scrub"`.
    ///
    /// Args:
    ///   asset: Target `PhotoAsset` to decode for instant arrow-key scrubbing.
    ///   maxPixelSize: Bounding longest-edge pixel resolution (typically `1600–2048 px`).
    ///
    /// Returns:
    ///   Cached or newly uploaded `RenderedFrame` at `tier: .fastScrub` (or higher if already cached).
    ///
    /// Throws:
    ///   `RAWDecodeError`, `PhotosServiceError`, or `CancellationError`.
    func decodeScrubPreviewFrame(for asset: PhotoAsset, maxPixelSize: Int) async throws -> RenderedFrame {
        try await decodeScrubPreviewFrame(
            for: asset,
            maxPixelSize: maxPixelSize,
            allowNetworkAccess: true
        )
    }

    /// Decodes or coalesces an in-flight `#scrub` preview frame, allowing interactive Loupe callers
    /// to fetch from iCloud (`allowNetworkAccess: true`) while keeping background neighbor prefetch
    /// strictly local (`allowNetworkAccess: false`).
    ///
    /// Args:
    ///   asset: Target `PhotoAsset` to decode.
    ///   maxPixelSize: Bounding longest-edge pixel resolution.
    ///   allowNetworkAccess: Whether PhotoKit may fetch missing thumbnails from iCloud over the network.
    ///
    /// Returns:
    ///   Cached or newly uploaded `RenderedFrame` at `tier: .fastScrub` (or higher if already cached).
    ///
    /// Throws:
    ///   `RAWDecodeError`, `PhotosServiceError`, or `CancellationError`.
    func decodeScrubPreviewFrame(
        for asset: PhotoAsset,
        maxPixelSize: Int,
        allowNetworkAccess: Bool
    ) async throws -> RenderedFrame {
        let targetMax = max(256, maxPixelSize)
        if let hit = cachedFrame(for: asset, minimumTier: .fastScrub),
           cachedScrubFrameSatisfies(hit, targetMax: targetMax, asset: asset) {
            return hit
        }

        try Task.checkCancellation()
        let scrubKey: String
        if targetMax >= 2560 {
            scrubKey = "\(asset.id)#scrub-hi"
        } else if targetMax >= 1920 {
            scrubKey = "\(asset.id)#scrub-2k"
        } else {
            scrubKey = "\(asset.id)#scrub"
        }

        let (task, joinedLocalOnlyTask): (Task<RenderedFrame, Error>, Bool) = inFlightScrubTasks.withLock { tasks in
            if let existing = tasks[scrubKey], !existing.isCancelled {
                let existingAllowsNetwork = inFlightScrubNetworkFlags.withLock { $0[existing] ?? true }
                inFlightScrubWaiterCounts.withLock { $0[existing, default: 0] += 1 }
                return (existing, allowNetworkAccess && !existingAllowsNetwork)
            }
            let created = Task<RenderedFrame, Error> { [weak self] in
                guard let self else { throw CancellationError() }
                return try await self.performScrubPreviewDecode(
                    for: asset,
                    targetMax: targetMax,
                    allowNetworkAccess: allowNetworkAccess
                )
            }
            tasks[scrubKey] = created
            inFlightScrubNetworkFlags.withLock { $0[created] = allowNetworkAccess }
            inFlightScrubWaiterCounts.withLock { $0[created] = 1 }
            return (created, false)
        }

        let didRelease = OSAllocatedUnfairLock(initialState: false)
        let releaseWaiter: @Sendable (Bool) -> Void = { [weak self] cancelIfLast in
            let claimed = didRelease.withLock { released -> Bool in
                if released { return false }
                released = true
                return true
            }
            guard claimed, let self else { return }
            let shouldCancel = self.inFlightScrubTasks.withLock { tasks -> Bool in
                let remaining = self.inFlightScrubWaiterCounts.withLock { counts -> Int in
                    let next = (counts[task] ?? 1) - 1
                    if next <= 0 {
                        counts.removeValue(forKey: task)
                        return 0
                    }
                    counts[task] = next
                    return next
                }
                if remaining == 0 {
                    if tasks[scrubKey] == task {
                        tasks.removeValue(forKey: scrubKey)
                    }
                    _ = self.inFlightScrubNetworkFlags.withLock { $0.removeValue(forKey: task) }
                    return cancelIfLast
                }
                return false
            }
            if shouldCancel {
                task.cancel()
            }
        }

        do {
            let frame = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                releaseWaiter(true)
            }
            releaseWaiter(false)
            return frame
        } catch is CancellationError {
            releaseWaiter(false)
            throw CancellationError()
        } catch {
            releaseWaiter(false)
            // If an interactive caller (`allowNetworkAccess: true`) joined a local-only prefetch task
            // that failed due to an uncached iCloud thumbnail, retry immediately with network access permitted.
            if joinedLocalOnlyTask, !Task.isCancelled {
                return try await performScrubPreviewDecode(
                    for: asset,
                    targetMax: targetMax,
                    allowNetworkAccess: true
                )
            }
            throw error
        }
    }

    private func cachedScrubFrameSatisfies(_ hit: RenderedFrame, targetMax: Int, asset: PhotoAsset) -> Bool {
        if hit.tier >= .working4K {
            return true
        }
        guard targetMax >= 1920 else {
            return true
        }
        let requiredMinDim = targetMax >= 2560 ? 2560 : 1920
        let hitMaxDim = max(hit.pixelWidth, hit.pixelHeight)
        if hitMaxDim >= requiredMinDim {
            return true
        }
        let nativeMax = max(asset.metadata.pixelWidth ?? 0, asset.metadata.pixelHeight ?? 0)
        if nativeMax > 0 && hitMaxDim >= nativeMax {
            return true
        }
        return false
    }

    private func insertScrubTextureIfUpgrading(_ tex: SendableTexture, for assetID: String) {
        let key = "\(assetID)#scrub"
        if let existing = textureCache.texture(for: key),
           max(existing.width, existing.height) > max(tex.width, tex.height) {
            return
        }
        textureCache.insert(tex, for: key)
    }

    private func performScrubPreviewDecode(
        for asset: PhotoAsset,
        targetMax: Int,
        allowNetworkAccess: Bool
    ) async throws -> RenderedFrame {
        if let hit = cachedFrame(for: asset, minimumTier: .fastScrub),
           cachedScrubFrameSatisfies(hit, targetMax: targetMax, asset: asset) {
            return hit
        }
        try Task.checkCancellation()

        switch asset.origin {
        case let .localFile(url):
            if let metalContext {
                let tex = try await rawDecoder.decodeFastScrubTexture(
                    from: url,
                    maxPixelSize: targetMax,
                    metalContext: metalContext
                )
                insertScrubTextureIfUpgrading(tex, for: asset.id)
                return RenderedFrame(
                    backendObject: tex.texture,
                    pixelWidth: tex.width,
                    pixelHeight: tex.height,
                    isFullSensor: false,
                    tier: .fastScrub
                )
            }
            let cgImage = try await rawDecoder.decodePreview(from: url, maxPixelSize: targetMax)
            return RenderedFrame(
                backendObject: cgImage,
                previewCGImage: cgImage,
                pixelWidth: cgImage.width,
                pixelHeight: cgImage.height,
                isFullSensor: false,
                tier: .fastScrub
            )

        case let .photoLibrary(localID):
            if targetMax >= 1920 {
                // Crisp Loupe selection (2048–2560 px) and pinch-to-zoom bridge (3840 px) fast path:
                // clone the local unedited file via APFS copy-on-write and hardware-decode the camera's
                // embedded full-size RAW JPEG (~15–25 ms) via ImageIO instead of falling through to
                // pixelated PhotoKit `fastFormat: true` table thumbnails.
                if let metalContext,
                   let tempURL = await photosService.cloneLocalOriginalFileIfAvailable(localIdentifier: localID) {
                    defer { try? FileManager.default.removeItem(at: tempURL) }
                    try Task.checkCancellation()
                    do {
                        let tex = try await rawDecoder.decodeFastScrubTexture(
                            from: tempURL,
                            maxPixelSize: targetMax,
                            metalContext: metalContext
                        )
                        insertScrubTextureIfUpgrading(tex, for: asset.id)
                        return RenderedFrame(
                            backendObject: tex.texture,
                            pixelWidth: tex.width,
                            pixelHeight: tex.height,
                            isFullSensor: false,
                            tier: .fastScrub
                        )
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        // Fall through to PhotoKit high-quality delivery when local embedded preview fails.
                    }
                }

                try Task.checkCancellation()
                let cgImage = try await photosService.loadThumbnail(
                    localIdentifier: localID,
                    targetSize: CGSize(width: targetMax, height: targetMax),
                    fastFormat: false,
                    allowNetworkAccess: allowNetworkAccess
                )
                try Task.checkCancellation()
                if let metalContext {
                    let tex: SendableTexture
                    if let zeroCopy = try? await Task.detached(priority: .userInitiated, operation: { [rawDecoder] in
                        try rawDecoder.uploadFastPreview(cgImage: cgImage, metalContext: metalContext)
                    }).value {
                        tex = zeroCopy
                    } else {
                        tex = try await rawDecoder.upload(cgImage: cgImage, metalContext: metalContext)
                    }
                    insertScrubTextureIfUpgrading(tex, for: asset.id)
                    return RenderedFrame(
                        backendObject: tex.texture,
                        pixelWidth: tex.width,
                        pixelHeight: tex.height,
                        isFullSensor: false,
                        tier: .fastScrub
                    )
                }
                return RenderedFrame(
                    backendObject: cgImage,
                    previewCGImage: cgImage,
                    pixelWidth: cgImage.width,
                    pixelHeight: cgImage.height,
                    isFullSensor: false,
                    tier: .fastScrub
                )
            }

            // Use `fastFormat: true` with `min(targetMax, 1600)` so `PhotosLibraryService.loadThumbnail`
            // delivers sub-8 ms `.opportunistic` (`>= 768 px` degraded or `1600 px` preheated hit) frames.
            let photoTarget = min(targetMax, 1600)
            let cgImage = try await photosService.loadThumbnail(
                localIdentifier: localID,
                targetSize: CGSize(width: photoTarget, height: photoTarget),
                fastFormat: true,
                allowNetworkAccess: allowNetworkAccess
            )
            try Task.checkCancellation()
            if let metalContext {
                let tex: SendableTexture
                if let zeroCopy = try? await Task.detached(priority: .userInitiated, operation: { [rawDecoder] in
                    try rawDecoder.uploadFastPreview(cgImage: cgImage, metalContext: metalContext)
                }).value {
                    tex = zeroCopy
                } else {
                    tex = try await rawDecoder.upload(cgImage: cgImage, metalContext: metalContext)
                }
                insertScrubTextureIfUpgrading(tex, for: asset.id)
                return RenderedFrame(
                    backendObject: tex.texture,
                    pixelWidth: tex.width,
                    pixelHeight: tex.height,
                    isFullSensor: false,
                    tier: .fastScrub
                )
            }
            return RenderedFrame(
                backendObject: cgImage,
                previewCGImage: cgImage,
                pixelWidth: cgImage.width,
                pixelHeight: cgImage.height,
                isFullSensor: false,
                tier: .fastScrub
            )
        }
    }

    /// Demosaics or decodes Tier 2 working 4K (`.working4K`) or native 1:1 sensor (`.fullSensor`) frames,
    /// coalescing concurrent requests for the same `(asset.id, fullSensor)` tier so interactive Loupe loads
    /// join an already-running `prefetchNeighbors` RAW demosaic instead of spawning a duplicate GPU render.
    ///
    /// Args:
    ///   asset: Target `PhotoAsset` to decode.
    ///   fullSensor: When `true`, decodes full `1:1` native sensor pixels; otherwise caps at `4096 px`.
    ///   onDownloadProgress: Optional progress callback for iCloud PhotoKit transfers.
    ///
    /// Returns:
    ///   Tuple of decoded `RenderedFrame` (tagged `.fullSensor` or `.working4K`) plus any hydrated PhotoKit EXIF/filename.
    ///
    /// Throws:
    ///   `RAWDecodeError`, `PhotosServiceError`, or `CancellationError`.
    func decodeFrame(
        for asset: PhotoAsset,
        fullSensor: Bool,
        onDownloadProgress: (@Sendable (Double) -> Void)?
    ) async throws -> (frame: RenderedFrame, updatedMetadata: EXIFMetadata?, resolvedFilename: String?) {
        try await decodeFrame(
            for: asset,
            fullSensor: fullSensor,
            isInteractive: true,
            onDownloadProgress: onDownloadProgress
        )
    }

    private func decodeFrame(
        for asset: PhotoAsset,
        fullSensor: Bool,
        isInteractive: Bool,
        onDownloadProgress: (@Sendable (Double) -> Void)?
    ) async throws -> (frame: RenderedFrame, updatedMetadata: EXIFMetadata?, resolvedFilename: String?) {
        let resolvedTier: FrameQualityTier = fullSensor ? .fullSensor : .working4K
        let cacheKey = fullSensor ? "\(asset.id)#full" : "\(asset.id)#4k"

        if let hit = cachedFrame(for: asset, minimumTier: resolvedTier) {
            return (hit, nil, nil)
        }

        try Task.checkCancellation()

        typealias DecodeOutput = (frame: RenderedFrame, updatedMetadata: EXIFMetadata?, resolvedFilename: String?)

        let task: Task<DecodeOutput, Error> = inFlightDecodeTasks.withLock { tasks in
            if let existing = tasks[cacheKey], !existing.isCancelled {
                inFlightDecodeWaiterCounts.withLock { $0[existing, default: 0] += 1 }
                return existing
            }
            let created = Task<DecodeOutput, Error> { [weak self] in
                guard let self else { throw CancellationError() }
                return try await self.performFullDecodeFrame(
                    for: asset,
                    fullSensor: fullSensor,
                    resolvedTier: resolvedTier,
                    cacheKey: cacheKey,
                    isInteractive: isInteractive,
                    onDownloadProgress: onDownloadProgress
                )
            }
            tasks[cacheKey] = created
            inFlightDecodeWaiterCounts.withLock { $0[created] = 1 }
            return created
        }

        let didRelease = OSAllocatedUnfairLock(initialState: false)
        let releaseWaiter: @Sendable (Bool) -> Void = { [weak self] cancelIfLast in
            let claimed = didRelease.withLock { released -> Bool in
                if released { return false }
                released = true
                return true
            }
            guard claimed, let self else { return }
            let shouldCancel = self.inFlightDecodeTasks.withLock { tasks -> Bool in
                let remaining = self.inFlightDecodeWaiterCounts.withLock { counts -> Int in
                    let next = (counts[task] ?? 1) - 1
                    if next <= 0 {
                        counts.removeValue(forKey: task)
                        return 0
                    }
                    counts[task] = next
                    return next
                }
                if remaining == 0 {
                    if tasks[cacheKey] == task {
                        tasks.removeValue(forKey: cacheKey)
                    }
                    return cancelIfLast
                }
                return false
            }
            if shouldCancel {
                task.cancel()
            }
        }

        do {
            let output = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                releaseWaiter(true)
            }
            releaseWaiter(false)
            return output
        } catch {
            releaseWaiter(false)
            throw error
        }
    }

    private func performFullDecodeFrame(
        for asset: PhotoAsset,
        fullSensor: Bool,
        resolvedTier: FrameQualityTier,
        cacheKey: String,
        isInteractive: Bool,
        onDownloadProgress: (@Sendable (Double) -> Void)?
    ) async throws -> (frame: RenderedFrame, updatedMetadata: EXIFMetadata?, resolvedFilename: String?) {
        let maxDim: Int? = fullSensor ? nil : 4096

        if let hit = cachedFrame(for: asset, minimumTier: resolvedTier) {
            return (hit, nil, nil)
        }

        switch asset.origin {
        case let .localFile(url):
            if let metalContext {
                let tex = try await rawDecoder.decodeGPU(
                    from: url,
                    maxDimension: maxDim,
                    metalContext: metalContext,
                    isInteractive: isInteractive
                )
                textureCache.insert(tex, for: cacheKey)
                let frame = RenderedFrame(
                    backendObject: tex.texture,
                    pixelWidth: tex.width,
                    pixelHeight: tex.height,
                    isFullSensor: fullSensor,
                    tier: resolvedTier
                )
                return (frame, nil, nil)
            } else {
                let cg = try await rawDecoder.decodePreview(from: url, maxPixelSize: maxDim ?? 4096)
                let frame = RenderedFrame(
                    backendObject: cg,
                    previewCGImage: cg,
                    pixelWidth: cg.width,
                    pixelHeight: cg.height,
                    isFullSensor: fullSensor,
                    tier: resolvedTier
                )
                return (frame, nil, nil)
            }

        case let .photoLibrary(localID):
            // Loupe browsing honors Apple Photos user edits (`preferRenderedEdits: true`) when present.
            let payload = try await photosService.loadOriginalPayload(
                localIdentifier: localID,
                preferRenderedEdits: true,
                onProgress: onDownloadProgress
            )
            defer {
                if case let .rawFile(tempURL, _, _, _) = payload {
                    try? FileManager.default.removeItem(at: tempURL)
                }
            }

            if let metalContext {
                let tex: SendableTexture
                switch payload {
                case let .rawFile(tempURL, _, _, _):
                    tex = try await rawDecoder.decodeGPU(
                        from: tempURL,
                        maxDimension: maxDim,
                        metalContext: metalContext,
                        isInteractive: isInteractive
                    )
                case let .imageData(data, _, isRAW, uti, orientation, _):
                    tex = try await rawDecoder.decodeGPU(
                        from: data,
                        isRAW: isRAW,
                        identifierHint: uti,
                        orientation: orientation,
                        maxDimension: maxDim,
                        metalContext: metalContext,
                        isInteractive: isInteractive
                    )
                }
                textureCache.insert(tex, for: cacheKey)
                let frame = RenderedFrame(
                    backendObject: tex.texture,
                    pixelWidth: tex.width,
                    pixelHeight: tex.height,
                    isFullSensor: fullSensor,
                    tier: resolvedTier
                )
                return (frame, payload.metadata, payload.filename)
            } else {
                let cg: CGImage
                switch payload {
                case let .rawFile(tempURL, _, _, _):
                    cg = try await rawDecoder.decodePreview(from: tempURL, maxPixelSize: maxDim ?? 4096)
                case let .imageData(data, _, _, _, _, _):
                    cg = try await rawDecoder.decodePreview(from: data, maxPixelSize: maxDim ?? 4096)
                }
                let frame = RenderedFrame(
                    backendObject: cg,
                    previewCGImage: cg,
                    pixelWidth: cg.width,
                    pixelHeight: cg.height,
                    isFullSensor: fullSensor,
                    tier: resolvedTier
                )
                return (frame, payload.metadata, payload.filename)
            }
        }
    }

    /// Pre-populates `TextureCache` with directional `±3` (`<= 6`) `#scrub` neighbor textures and
    /// optional `#4k` promotion for up to the first 2 immediate neighbors while cancelling stale tasks.
    ///
    /// Args:
    ///   center: Currently displayed `PhotoAsset`.
    ///   orderedNeighbors: Directionally ordered neighbor assets (up to `6` retained).
    ///   scrubPixelSize: Longest-edge pixel cap for `#scrub` textures.
    ///   promoteAdjacentTo4K: When `true`, also warms up to `orderedNeighbors.prefix(2)` at `.working4K` in `.utility` priority.
    func prefetchNeighbors(
        center: PhotoAsset,
        orderedNeighbors: [PhotoAsset],
        scrubPixelSize: Int,
        promoteAdjacentTo4K: Bool
    ) {
        guard metalContext != nil else { return }

        var seenIDs = Set<String>([center.id])
        var dedupedNeighbors: [PhotoAsset] = []
        dedupedNeighbors.reserveCapacity(6)
        for neighbor in orderedNeighbors where dedupedNeighbors.count < 6 {
            if seenIDs.insert(neighbor.id).inserted {
                dedupedNeighbors.append(neighbor)
            }
        }

        let keepAssetIDs = seenIDs
        let windowNeighbors = dedupedNeighbors
        let targetScrubSize = max(256, scrubPixelSize)

        prefetchTasks.withLock { tasks in
            let staleKeys = tasks.keys.filter { key in
                !keepAssetIDs.contains(Self.assetID(fromPrefetchKey: key))
            }
            for key in staleKeys {
                if let task = tasks.removeValue(forKey: key) {
                    task.cancel()
                }
            }

            for (index, neighbor) in windowNeighbors.enumerated() {
                if cachedFrame(for: neighbor, minimumTier: .fastScrub) == nil {
                    let scrubKey = "\(neighbor.id)#scrub"
                    if tasks[scrubKey] == nil {
                        let priority: TaskPriority = index < 2 ? .userInitiated : .utility
                        tasks[scrubKey] = Task.detached(priority: priority) { [weak self] in
                            guard let self, !Task.isCancelled else { return }
                            _ = try? await self.decodeScrubPreviewFrame(
                                for: neighbor,
                                maxPixelSize: targetScrubSize,
                                allowNetworkAccess: false
                            )
                            self.finishPrefetchTask(forKey: scrubKey)
                        }
                    }
                }
            }

            if promoteAdjacentTo4K {
                for adjacent in windowNeighbors.prefix(2) {
                    if cachedFrame(for: adjacent, minimumTier: .working4K) == nil {
                        let workKey = "\(adjacent.id)#4k"
                        if tasks[workKey] == nil {
                            tasks[workKey] = Task.detached(priority: .utility) { [weak self] in
                                guard let self, !Task.isCancelled else { return }
                                _ = try? await self.decodeFrame(
                                    for: adjacent,
                                    fullSensor: false,
                                    isInteractive: false,
                                    onDownloadProgress: nil
                                )
                                self.finishPrefetchTask(forKey: workKey)
                            }
                        }
                    }
                }
            }
        }
    }

    /// Builds a disk-backed deep-zoom `1024 px` Display P3 tile pyramid directly from a full-resolution
    /// ultra-wide asset (such as pre-existing `> 8,192 px` panoramas stored in `"Kestrel Masters"` or local folders).
    ///
    /// Runs off `@MainActor` inside an `autoreleasepool` with uncached `ImageIO` reads so `16,384 px`
    /// single-texture Metal limits never block true `1:1` zoom.
    ///
    /// Args:
    ///   asset: Target ultra-wide non-RAW `PhotoAsset`.
    ///   directory: Destination directory where `manifest.json` and `tiles/L<k>/` are written.
    ///
    /// Returns:
    ///   The generated `PanoramaTilePyramidManifest`, or `nil` if the image fits within `8,192 px`.
    func buildTilePyramid(for asset: PhotoAsset, into directory: URL) async throws -> PanoramaTilePyramidManifest? {
        try Task.checkCancellation()
        switch asset.origin {
        case let .localFile(url):
            return try await Task.detached(priority: .userInitiated) {
                try Self.buildTilePyramidFromFileURL(url, into: directory)
            }.value
        case let .photoLibrary(localID):
            let payload = try await photosService.loadOriginalPayload(
                localIdentifier: localID,
                preferRenderedEdits: true
            )
            defer {
                if case let .rawFile(tempURL, _, _, _) = payload {
                    try? FileManager.default.removeItem(at: tempURL)
                }
            }
            switch payload {
            case let .rawFile(tempURL, _, _, _):
                return try await Task.detached(priority: .userInitiated) {
                    try Self.buildTilePyramidFromFileURL(tempURL, into: directory)
                }.value
            case let .imageData(data, _, _, _, _, _):
                return try await Task.detached(priority: .userInitiated) {
                    try Self.buildTilePyramidFromData(data, into: directory)
                }.value
            }
        }
    }

    private static func buildTilePyramidFromFileURL(_ url: URL, into directory: URL) throws -> PanoramaTilePyramidManifest? {
        try autoreleasepool {
            try Task.checkCancellation()
            let options = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let source = CGImageSourceCreateWithURL(url as CFURL, options),
                  let fullImage = CGImageSourceCreateImageAtIndex(source, 0, options) else {
                return nil
            }
            guard max(fullImage.width, fullImage.height) > 8_192 else {
                return nil
            }
            try Task.checkCancellation()
            return try PanoramaTilePyramid.buildPyramid(from: fullImage, into: directory, tileSize: 1_024, jpegQuality: 0.92)
        }
    }

    private static func buildTilePyramidFromData(_ data: Data, into directory: URL) throws -> PanoramaTilePyramidManifest? {
        try autoreleasepool {
            try Task.checkCancellation()
            let options = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let source = CGImageSourceCreateWithData(data as CFData, options),
                  let fullImage = CGImageSourceCreateImageAtIndex(source, 0, options) else {
                return nil
            }
            guard max(fullImage.width, fullImage.height) > 8_192 else {
                return nil
            }
            try Task.checkCancellation()
            return try PanoramaTilePyramid.buildPyramid(from: fullImage, into: directory, tileSize: 1_024, jpegQuality: 0.92)
        }
    }

    /// Preempts speculative background neighbor prefetches for assets other than `assetID` so interactive
    /// Loupe zoom and selection decodes never queue behind a neighbor's multi-hundred-millisecond RAW demosaic.
    ///
    /// Note: Preserves immediate visual feedback per Apple's Human Interface Guidelines
    /// (`https://developer.apple.com/design/human-interface-guidelines`).
    ///
    /// Args:
    ///   assetID: Identifier of the actively focused `PhotoAsset` receiving interactive priority.
    func prioritizeInteractiveDecode(for assetID: String) {
        let cancelledTasks = prefetchTasks.withLock { tasks -> [Task<Void, Never>] in
            let keysToCancel = tasks.keys.filter { key in
                Self.assetID(fromPrefetchKey: key) != assetID
            }
            var toCancel: [Task<Void, Never>] = []
            toCancel.reserveCapacity(keysToCancel.count)
            for key in keysToCancel {
                if let task = tasks.removeValue(forKey: key) {
                    toCancel.append(task)
                }
            }
            return toCancel
        }
        for task in cancelledTasks {
            task.cancel()
        }
    }

    /// Purges all in-flight decode/prefetch tasks, GPU `TextureCache` entries, and Core Image caches.
    func clearCaches() {
        cancelAllInFlightWork()
        textureCache.removeAll()
        metalContext?.clearCoreImageCaches()
    }

    /// Trims GPU `TextureCache` to `targetBytes`, cancels background neighbor prefetch tasks, and flushes Core Image caches.
    ///
    /// Preserves smooth Loupe responsiveness under Unified Memory pressure per
    /// `https://developer.apple.com/design/human-interface-guidelines`.
    ///
    /// Args:
    ///   targetBytes: Target byte ceiling for cached GPU textures (`<= 0` performs a full `clearCaches()`).
    func trimCaches(targetBytes: Int) {
        if targetBytes <= 0 {
            clearCaches()
            return
        }
        cancelPrefetchWork()
        textureCache.trim(toBytes: targetBytes)
        metalContext?.clearCoreImageCaches()
    }

    private func cancelPrefetchWork() {
        let activePrefetch = prefetchTasks.withLock { tasks -> [Task<Void, Never>] in
            let all = Array(tasks.values)
            tasks.removeAll()
            return all
        }
        for task in activePrefetch {
            task.cancel()
        }
    }

    private func cancelAllInFlightWork() {
        cancelPrefetchWork()

        let activeScrub = inFlightScrubTasks.withLock { tasks -> [Task<RenderedFrame, Error>] in
            let all = Array(tasks.values)
            tasks.removeAll()
            inFlightScrubNetworkFlags.withLock { $0.removeAll() }
            inFlightScrubWaiterCounts.withLock { $0.removeAll() }
            return all
        }
        for task in activeScrub {
            task.cancel()
        }

        let activeDecodes = inFlightDecodeTasks.withLock { tasks
            -> [Task<(frame: RenderedFrame, updatedMetadata: EXIFMetadata?, resolvedFilename: String?), Error>] in
            let all = Array(tasks.values)
            tasks.removeAll()
            inFlightDecodeWaiterCounts.withLock { $0.removeAll() }
            return all
        }
        for task in activeDecodes {
            task.cancel()
        }
    }

    private func finishPrefetchTask(forKey key: String) {
        prefetchTasks.withLock { tasks in
            guard !Task.isCancelled else { return }
            tasks.removeValue(forKey: key)
        }
    }

    private static func assetID(fromPrefetchKey key: String) -> String {
        if let hashIdx = key.lastIndex(of: "#") {
            return String(key[..<hashIdx])
        }
        return key
    }
}
