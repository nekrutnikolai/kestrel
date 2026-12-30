import CoreGraphics
import Foundation
import KestrelCompute
import KestrelCore
import KestrelML
import KestrelPhotos
import KestrelUI
import Metal
import SwiftUI
import simd

/// Composition-root adapters wiring concrete Apple Silicon Metal, Vision/CoreML, SQLite,
/// and PhotoKit engines into `KestrelCore`'s decoupled service contracts.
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
        let grouper = LiveBaselineGroupingAdapter(visionAnalyzer: visionAnalyzer)
        let mockFallbacks = MockKestrelServices.make()

        let services = KestrelServices(
            photoSource: photoSource,
            imageRenderer: imageRenderer,
            grouper: grouper,
            focusStacker: mockFallbacks.focusStacker,
            panoramaStitcher: mockFallbacks.panoramaStitcher,
            speciesID: mockFallbacks.speciesID,
            exporter: mockFallbacks.exporter,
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
        if let mtlTexture = frame?.backendObject as? MTLTexture {
            return AnyView(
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
            )
        }
        return FallbackViewportSurfaceProvider().makeViewport(
            frame: frame,
            fallbackImage: fallbackImage,
            zoomScale: zoomScale,
            panOffset: panOffset,
            drawableSize: drawableSize,
            exposureEV: exposureEV,
            focusPeaking: focusPeaking,
            accessibilityDescription: accessibilityDescription,
            onDoubleClick: onDoubleClick,
            onHighZoomRequested: onHighZoomRequested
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

    func loadThumbnail(for asset: PhotoAsset, maxPixelSize: Int, fastFormat: Bool) async throws -> CGImage {
        switch asset.origin {
        case let .localFile(url):
            return try await rawDecoder.decodePreview(from: url, maxPixelSize: maxPixelSize)
        case let .photoLibrary(localID):
            let size = CGSize(width: maxPixelSize, height: maxPixelSize)
            return try await photosService.loadThumbnail(localIdentifier: localID, targetSize: size, fastFormat: fastFormat)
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
            return RenderedFrame(backendObject: tex.texture, pixelWidth: tex.width, pixelHeight: tex.height, isFullSensor: false)
        }
        return RenderedFrame(backendObject: cgImage, pixelWidth: cgImage.width, pixelHeight: cgImage.height, isFullSensor: false)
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
                return (RenderedFrame(backendObject: cg, pixelWidth: cg.width, pixelHeight: cg.height, isFullSensor: fullSensor), nil, nil)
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
                let frame = RenderedFrame(backendObject: cg, pixelWidth: cg.width, pixelHeight: cg.height, isFullSensor: fullSensor)
                return (frame, payload.metadata, payload.filename)
            }
        }
    }

    func clearCaches() {
        textureCache.removeAll()
    }
}

/// Baseline grouping adapter pairing `TemporalGrouper` with `VisionAnalyzer` subject-sharpness scoring.
struct LiveBaselineGroupingAdapter: GroupingService {
    let visionAnalyzer: VisionAnalyzer
    let base = BaselineGroupingService()

    func classifyGroups(
        assets: [PhotoAsset],
        maxBurstGapSeconds: TimeInterval,
        loadPreview: (@Sendable (PhotoAsset) async throws -> CGImage)?
    ) async -> [PhotoGroup] {
        await base.classifyGroups(assets: assets, maxBurstGapSeconds: maxBurstGapSeconds, loadPreview: loadPreview)
    }

    func rankBursts(
        assets: [PhotoAsset],
        groups: [PhotoGroup],
        loadPreview: @Sendable (PhotoAsset) async throws -> CGImage
    ) async -> (groups: [PhotoGroup], scores: [String: Double]) {
        let burstIDs = Set(groups.filter { $0.kind == .burst }.flatMap(\.assetIDs))
        var scores: [String: Double] = [:]
        for asset in assets where burstIDs.contains(asset.id) {
            if Task.isCancelled { break }
            if let existing = asset.sharpnessScore {
                scores[asset.id] = existing
                continue
            }
            if let preview = try? await loadPreview(asset) {
                scores[asset.id] = visionAnalyzer.scoreSubjectSharpness(of: preview)
            }
        }

        let assetLookup = Dictionary(uniqueKeysWithValues: assets.map { ($0.id, $0) })
        var updatedGroups = groups
        for gIdx in updatedGroups.indices where updatedGroups[gIdx].kind == .burst {
            let members = updatedGroups[gIdx].assetIDs.compactMap { assetLookup[$0] }
            let scored = members.filter { scores[$0.id] != nil }
            updatedGroups[gIdx].recommendedAssetID = scored.max {
                (scores[$0.id] ?? 0) < (scores[$1.id] ?? 0)
            }?.id
        }
        return (updatedGroups, scores)
    }

    func splitGroup(_ group: PhotoGroup, beforeAssetID: String) -> [PhotoGroup] {
        base.splitGroup(group, beforeAssetID: beforeAssetID)
    }

    func mergeGroups(_ selectedGroups: [PhotoGroup], as kind: GroupKind?) -> PhotoGroup? {
        base.mergeGroups(selectedGroups, as: kind)
    }

    func reclassifyGroup(_ group: PhotoGroup, to kind: GroupKind) -> PhotoGroup {
        base.reclassifyGroup(group, to: kind)
    }
}
