import CoreGraphics
import CoreImage
import Foundation
import ImageIO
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
                        return try await Self.decodeRAWTo16BitCGImage(
                            source: .fileURL(url),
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
                        return try await Self.decodeRAWTo16BitCGImage(
                            source: .fileURL(tempURL),
                            targetMax: targetMax,
                            metalContext: metalContext,
                            rawDecoder: rawDecoder
                        )
                    case let .imageData(data, _, isRAW, uti, orientation, _):
                        if isRAW {
                            return try await Self.decodeRAWTo16BitCGImage(
                                source: .data(data, identifierHint: uti, orientation: orientation),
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

    fileprivate enum RAWSource: Sendable {
        case fileURL(URL)
        case data(Data, identifierHint: String?, orientation: CGImagePropertyOrientation)
    }

    /// Demosaics a local camera RAW URL or in-memory RAW payload via `CIRAWFilter` into a 16-bit
    /// Display P3 `CGImage`, falling back to `AppleRAWDecoder.decodePreview` only if `CIRAWFilter`
    /// cannot open the format.
    fileprivate static func decodeRAWTo16BitCGImage(
        source: RAWSource,
        targetMax: Int,
        metalContext: MetalContext?,
        rawDecoder: AppleRAWDecoder
    ) async throws -> CGImage {
        try Task.checkCancellation()
        let rendered: CGImage? = try await Task.detached(priority: .userInitiated) {
            try autoreleasepool {
                try Task.checkCancellation()
                let rawFilter: CIRAWFilter?
                let orientation: CGImagePropertyOrientation?
                switch source {
                case let .fileURL(url):
                    rawFilter = CIRAWFilter(imageURL: url)
                    orientation = nil
                case let .data(data, identifierHint, dataOrientation):
                    rawFilter = CIRAWFilter(imageData: data, identifierHint: identifierHint)
                    orientation = dataOrientation
                }
                guard let rawFilter else { return nil }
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
        let fallbackMax = targetMax > 0 ? targetMax : 16_384
        switch source {
        case let .fileURL(url):
            return try await rawDecoder.decodePreview(from: url, maxPixelSize: fallbackMax)
        case let .data(data, _, _):
            return try await rawDecoder.decodePreview(from: data, maxPixelSize: fallbackMax)
        }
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

/// Thread-safe reference-counted in-flight `Task` coalescer cancelling the underlying task only
/// when the final waiter cancels.
private final class RefCountedTaskCoalescer<Value: Sendable, Metadata: Sendable>: @unchecked Sendable {
    private struct Entry {
        let task: Task<Value, Error>
        var metadata: Metadata
        var waiters: Int
    }

    private let lock = OSAllocatedUnfairLock<[String: Entry]>(initialState: [:])

    func run(
        key: String,
        canJoin: @escaping @Sendable (Metadata) -> Bool = { _ in true },
        initialMetadata: Metadata,
        operation: @escaping @Sendable () async throws -> Value
    ) async throws -> (value: Value, joinedMetadata: Metadata?) {
        let (task, joinedMetadata): (Task<Value, Error>, Metadata?) = lock.withLock { entries in
            if var existing = entries[key], !existing.task.isCancelled, canJoin(existing.metadata) {
                existing.waiters += 1
                entries[key] = existing
                return (existing.task, existing.metadata)
            }
            let created = Task<Value, Error> {
                try await operation()
            }
            entries[key] = Entry(task: created, metadata: initialMetadata, waiters: 1)
            return (created, nil)
        }

        let didRelease = OSAllocatedUnfairLock(initialState: false)
        let releaseWaiter: @Sendable (Bool) -> Void = { [weak self] cancelIfLast in
            let claimed = didRelease.withLock { released -> Bool in
                if released { return false }
                released = true
                return true
            }
            guard claimed, let self else { return }
            let shouldCancel = self.lock.withLock { entries -> Bool in
                guard var entry = entries[key], entry.task == task else { return false }
                entry.waiters -= 1
                if entry.waiters <= 0 {
                    entries.removeValue(forKey: key)
                    return cancelIfLast
                }
                entries[key] = entry
                return false
            }
            if shouldCancel {
                task.cancel()
            }
        }

        do {
            let value = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                releaseWaiter(true)
            }
            releaseWaiter(false)
            return (value, joinedMetadata)
        } catch {
            releaseWaiter(false)
            throw error
        }
    }

    func cancelAll() {
        let tasks = lock.withLock { entries -> [Task<Value, Error>] in
            let all = entries.values.map(\.task)
            entries.removeAll()
            return all
        }
        for task in tasks {
            task.cancel()
        }
    }
}

/// Bridges `AppleRAWDecoder` + `TextureCache` + `PhotosLibraryService` into `ImageRenderService`.
final class LiveImageRenderAdapter: ImageRenderService, @unchecked Sendable {
    private struct ScrubRequestMetadata: Sendable {
        let allowNetworkAccess: Bool
        let targetMax: Int
    }

    private struct DecodeOutput: @unchecked Sendable {
        let frame: RenderedFrame
        let updatedMetadata: EXIFMetadata?
        let resolvedFilename: String?
    }

    let metalContext: MetalContext?
    let rawDecoder: AppleRAWDecoder
    let photosService: PhotosLibraryService
    let textureCache: TextureCache
    private let prefetchTasks = OSAllocatedUnfairLock<[String: Task<Void, Never>]>(initialState: [:])
    private let scrubCoalescer = RefCountedTaskCoalescer<RenderedFrame, ScrubRequestMetadata>()
    private let decodeCoalescer = RefCountedTaskCoalescer<DecodeOutput, Bool>()

    private static func scrubCacheKey(for assetID: String) -> String {
        "\(assetID)#scrub"
    }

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
            (Self.scrubCacheKey(for: asset.id), .fastScrub)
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
        // Unified `#scrub` key across cache lookup, insert, prefetch, and coalescer.
        let scrubKey = Self.scrubCacheKey(for: asset.id)
        let joinedLocalOnly = OSAllocatedUnfairLock(initialState: false)

        do {
            let result = try await scrubCoalescer.run(
                key: scrubKey,
                canJoin: { existing in
                    guard existing.targetMax >= targetMax else { return false }
                    if allowNetworkAccess && !existing.allowNetworkAccess {
                        joinedLocalOnly.withLock { $0 = true }
                    }
                    return true
                },
                initialMetadata: ScrubRequestMetadata(
                    allowNetworkAccess: allowNetworkAccess,
                    targetMax: targetMax
                ),
                operation: { [weak self] in
                    guard let self else { throw CancellationError() }
                    return try await self.performScrubPreviewDecode(
                        for: asset,
                        targetMax: targetMax,
                        allowNetworkAccess: allowNetworkAccess
                    )
                }
            )
            return result.value
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // If an interactive caller (`allowNetworkAccess: true`) joined a local-only prefetch task
            // that failed due to an uncached iCloud thumbnail, retry immediately with network access permitted.
            if joinedLocalOnly.withLock({ $0 }), !Task.isCancelled {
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
        let key = Self.scrubCacheKey(for: assetID)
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

        let result = try await decodeCoalescer.run(
            key: cacheKey,
            initialMetadata: fullSensor,
            operation: { [weak self] in
                guard let self else { throw CancellationError() }
                let out = try await self.performFullDecodeFrame(
                    for: asset,
                    fullSensor: fullSensor,
                    resolvedTier: resolvedTier,
                    cacheKey: cacheKey,
                    isInteractive: isInteractive,
                    onDownloadProgress: onDownloadProgress
                )
                return DecodeOutput(
                    frame: out.frame,
                    updatedMetadata: out.updatedMetadata,
                    resolvedFilename: out.resolvedFilename
                )
            }
        )
        return (result.value.frame, result.value.updatedMetadata, result.value.resolvedFilename)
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
                    let scrubKey = Self.scrubCacheKey(for: neighbor.id)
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
    /// Runs off `@MainActor` inside an `autoreleasepool` with uncached `ImageIO` reads (and routes RAW
    /// assets through `CIRAWFilter` at native resolution while applying EXIF orientation) so `16,384 px`
    /// single-texture Metal limits never block true `1:1` zoom. Removes partial `tiles/` and `manifest.json`
    /// if generation fails or is cancelled.
    ///
    /// Args:
    ///   asset: Target ultra-wide `PhotoAsset`.
    ///   directory: Destination directory where `manifest.json` and `tiles/L<k>/` are written.
    ///
    /// Returns:
    ///   The generated `PanoramaTilePyramidManifest`, or `nil` if the image fits within `8,192 px`.
    func buildTilePyramid(for asset: PhotoAsset, into directory: URL) async throws -> PanoramaTilePyramidManifest? {
        try Task.checkCancellation()
        do {
            switch asset.origin {
            case let .localFile(url):
                if asset.metadata.isRAW || EXIFExtractor.isRAWURL(url) {
                    let rawImage = try await LiveServicesFactory.decodeRAWTo16BitCGImage(
                        source: .fileURL(url),
                        targetMax: 0,
                        metalContext: metalContext,
                        rawDecoder: rawDecoder
                    )
                    return try await Self.buildTilePyramidFromCGImage(rawImage, into: directory)
                }
                return try await Task.detached(priority: .userInitiated) { [metalContext] in
                    try Self.buildTilePyramidFromImageSource(
                        url: url,
                        data: nil,
                        overrideOrientation: nil,
                        metalContext: metalContext,
                        into: directory
                    )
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
                    let rawImage = try await LiveServicesFactory.decodeRAWTo16BitCGImage(
                        source: .fileURL(tempURL),
                        targetMax: 0,
                        metalContext: metalContext,
                        rawDecoder: rawDecoder
                    )
                    return try await Self.buildTilePyramidFromCGImage(rawImage, into: directory)
                case let .imageData(data, _, isRAW, uti, orientation, _):
                    if isRAW {
                        let rawImage = try await LiveServicesFactory.decodeRAWTo16BitCGImage(
                            source: .data(data, identifierHint: uti, orientation: orientation),
                            targetMax: 0,
                            metalContext: metalContext,
                            rawDecoder: rawDecoder
                        )
                        return try await Self.buildTilePyramidFromCGImage(rawImage, into: directory)
                    }
                    return try await Task.detached(priority: .userInitiated) { [metalContext] in
                        try Self.buildTilePyramidFromImageSource(
                            url: nil,
                            data: data,
                            overrideOrientation: orientation,
                            metalContext: metalContext,
                            into: directory
                        )
                    }.value
                }
            }
        } catch {
            Self.cleanupPartialPyramid(in: directory)
            throw error
        }
    }

    private static func buildTilePyramidFromCGImage(
        _ fullImage: CGImage,
        into directory: URL
    ) async throws -> PanoramaTilePyramidManifest? {
        try Task.checkCancellation()
        guard max(fullImage.width, fullImage.height) > 8_192 else {
            return nil
        }
        return try await Task.detached(priority: .userInitiated) {
            try autoreleasepool {
                try Task.checkCancellation()
                return try PanoramaTilePyramid.buildPyramid(
                    from: fullImage,
                    into: directory,
                    tileSize: 1_024,
                    jpegQuality: 0.92
                )
            }
        }.value
    }

    private static func buildTilePyramidFromImageSource(
        url: URL?,
        data: Data?,
        overrideOrientation: CGImagePropertyOrientation?,
        metalContext: MetalContext?,
        into directory: URL
    ) throws -> PanoramaTilePyramidManifest? {
        try autoreleasepool {
            try Task.checkCancellation()
            let options = [kCGImageSourceShouldCache: false] as CFDictionary
            let source: CGImageSource?
            if let url {
                source = CGImageSourceCreateWithURL(url as CFURL, options)
            } else if let data {
                source = CGImageSourceCreateWithData(data as CFData, options)
            } else {
                source = nil
            }
            guard let source else { return nil }

            let props = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any]
            if let w = (props?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
               let h = (props?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
               max(w, h) <= 8_192 {
                return nil
            }

            let rawOrientationValue = (props?[kCGImagePropertyOrientation] as? NSNumber)?.uint32Value
            let exifOrientation = rawOrientationValue.flatMap(CGImagePropertyOrientation.init(rawValue:)) ?? .up
            let resolvedOrientation: CGImagePropertyOrientation
            if let overrideOrientation, overrideOrientation != .up {
                resolvedOrientation = overrideOrientation
            } else {
                resolvedOrientation = exifOrientation
            }

            try Task.checkCancellation()
            guard let decodedImage = CGImageSourceCreateImageAtIndex(source, 0, options) else {
                return nil
            }
            guard max(decodedImage.width, decodedImage.height) > 8_192 else {
                return nil
            }

            let orientedImage = applyOrientation(
                resolvedOrientation,
                to: decodedImage,
                metalContext: metalContext
            )
            try Task.checkCancellation()
            return try PanoramaTilePyramid.buildPyramid(
                from: orientedImage,
                into: directory,
                tileSize: 1_024,
                jpegQuality: 0.92
            )
        }
    }

    private static func applyOrientation(
        _ orientation: CGImagePropertyOrientation,
        to image: CGImage,
        metalContext: MetalContext?
    ) -> CGImage {
        guard orientation != .up else { return image }
        var ciImage = CIImage(cgImage: image).oriented(orientation)
        let origin = ciImage.extent.origin
        if origin != .zero {
            ciImage = ciImage.transformed(by: CGAffineTransform(translationX: -origin.x, y: -origin.y))
        }
        let displayP3 = metalContext?.displayP3ColorSpace
            ?? CGColorSpace(name: CGColorSpace.displayP3)
            ?? CGColorSpaceCreateDeviceRGB()
        let ciContext = metalContext?.ciContext ?? CIContext(options: [
            .workingColorSpace: displayP3,
            .outputColorSpace: displayP3,
            .cacheIntermediates: false
        ])
        let format: CIFormat = image.bitsPerComponent > 8 ? .RGBA16 : .RGBA8
        let oriented = ciContext.createCGImage(
            ciImage,
            from: ciImage.extent.integral,
            format: format,
            colorSpace: displayP3,
            deferred: false
        )
        if let metalContext {
            metalContext.clearCoreImageCaches()
        } else {
            ciContext.clearCaches()
        }
        return oriented ?? image
    }

    private static func cleanupPartialPyramid(in directory: URL) {
        let fm = FileManager.default
        let tilesDir = directory.appendingPathComponent("tiles", isDirectory: true)
        let manifestURL = directory.appendingPathComponent("manifest.json")
        try? fm.removeItem(at: tilesDir)
        try? fm.removeItem(at: manifestURL)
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
        scrubCoalescer.cancelAll()
        decodeCoalescer.cancelAll()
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
