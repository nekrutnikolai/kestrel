import CoreGraphics
import Foundation

/// Baseline pure-Swift `GroupingService` backed by `TemporalGrouper` and manual group-editing helpers.
///
/// Used both in `MockKestrelServices` and as a fallback before `KestrelML`'s multi-signal ANE grouper attaches.
public struct BaselineGroupingService: GroupingService {
    /// Creates a baseline temporal grouping service.
    public init() {}

    /// Partitions chronological assets into temporal bursts and singles without decoding pixel previews.
    ///
    /// Args:
    ///   assets: Chronologically sorted `PhotoAsset` collection.
    ///   maxBurstGapSeconds: Maximum capture-time delta in seconds within a continuous burst.
    ///   loadPreview: Ignored by the baseline temporal grouper.
    ///
    /// Returns:
    ///   Chronological `[PhotoGroup]` array.
    public func classifyGroups(
        assets: [PhotoAsset],
        maxBurstGapSeconds: TimeInterval,
        loadPreview: (@Sendable (PhotoAsset) async throws -> CGImage)?
    ) async -> [PhotoGroup] {
        _ = loadPreview
        return TemporalGrouper(maxBurstGapSeconds: maxBurstGapSeconds).group(assets: assets)
    }

    /// Assigns `recommendedAssetID` on burst groups from any pre-existing `sharpnessScore` values.
    ///
    /// Args:
    ///   assets: Source `PhotoAsset` collection.
    ///   groups: Candidate `[PhotoGroup]` list to crown.
    ///   loadPreview: Ignored by the baseline temporal ranker.
    ///
    /// Returns:
    ///   Tuple of updated `[PhotoGroup]` items and `[assetID: sharpnessScore]` map.
    public func rankBursts(
        assets: [PhotoAsset],
        groups: [PhotoGroup],
        loadPreview: @Sendable (PhotoAsset) async throws -> CGImage
    ) async -> (groups: [PhotoGroup], scores: [String: Double]) {
        _ = loadPreview
        let assetLookup = Dictionary(uniqueKeysWithValues: assets.map { ($0.id, $0) })
        var updatedGroups = groups
        var scores: [String: Double] = [:]

        for idx in updatedGroups.indices where updatedGroups[idx].kind == .burst {
            let members = updatedGroups[idx].assetIDs.compactMap { assetLookup[$0] }
            for member in members {
                if let existing = member.sharpnessScore {
                    scores[member.id] = existing
                }
            }
            let scored = members.filter { ($0.sharpnessScore ?? scores[$0.id]) != nil }
            updatedGroups[idx].recommendedAssetID = scored.max {
                (($0.sharpnessScore ?? scores[$0.id]) ?? 0) < (($1.sharpnessScore ?? scores[$1.id]) ?? 0)
            }?.id
        }
        return (updatedGroups, scores)
    }

    /// Splits `group` into two groups immediately before `beforeAssetID`.
    ///
    /// Args:
    ///   group: Group to split.
    ///   beforeAssetID: Member asset ID marking the start of the second sub-group.
    ///
    /// Returns:
    ///   Two sub-groups when `beforeAssetID` is an interior member; otherwise `[group]`.
    public func splitGroup(_ group: PhotoGroup, beforeAssetID: String) -> [PhotoGroup] {
        guard let splitIdx = group.assetIDs.firstIndex(of: beforeAssetID), splitIdx > 0 else {
            return [group]
        }
        let leftIDs = Array(group.assetIDs[..<splitIdx])
        let rightIDs = Array(group.assetIDs[splitIdx...])
        let left = PhotoGroup(
            id: "\(group.id)-a",
            kind: leftIDs.count > 1 ? group.kind : .single,
            assetIDs: leftIDs,
            recommendedAssetID: leftIDs.contains(group.recommendedAssetID ?? "") ? group.recommendedAssetID : nil,
            startDate: group.startDate
        )
        let right = PhotoGroup(
            id: "\(group.id)-b",
            kind: rightIDs.count > 1 ? group.kind : .single,
            assetIDs: rightIDs,
            recommendedAssetID: rightIDs.contains(group.recommendedAssetID ?? "") ? group.recommendedAssetID : nil,
            endDate: group.endDate
        )
        return [left, right]
    }

    /// Merges two or more groups into a single combined `PhotoGroup`.
    ///
    /// Args:
    ///   selectedGroups: Ordered groups to combine.
    ///   kind: Optional explicit `GroupKind` override (defaults to `.burst` for multi-frame).
    ///
    /// Returns:
    ///   Combined `PhotoGroup`, or `nil` when `selectedGroups` is empty.
    public func mergeGroups(_ selectedGroups: [PhotoGroup], as kind: GroupKind? = nil) -> PhotoGroup? {
        guard !selectedGroups.isEmpty else { return nil }
        let combinedIDs = selectedGroups.flatMap(\.assetIDs)
        let resolvedKind = kind ?? (combinedIDs.count > 1 ? .burst : .single)
        return PhotoGroup(
            id: "merged-\(selectedGroups[0].id)",
            kind: resolvedKind,
            assetIDs: combinedIDs,
            recommendedAssetID: selectedGroups.compactMap(\.recommendedAssetID).first,
            startDate: selectedGroups.compactMap(\.startDate).min(),
            endDate: selectedGroups.compactMap(\.endDate).max()
        )
    }

    /// Returns a copy of `group` reclassified to `kind`.
    ///
    /// Args:
    ///   group: Target `PhotoGroup`.
    ///   kind: Replacement `GroupKind`.
    ///
    /// Returns:
    ///   Updated `PhotoGroup`.
    public func reclassifyGroup(_ group: PhotoGroup, to kind: GroupKind) -> PhotoGroup {
        var copy = group
        copy.kind = kind
        return copy
    }
}

/// Instant, zero-hardware mock implementations of `KestrelServices` for decoupled `KestrelUI`
/// development, SwiftUI Previews, and fast state-machine unit testing.
public enum MockKestrelServices {
    /// Builds a deterministic `CGImage` placeholder of the requested dimensions.
    public static func makePlaceholderImage(width: Int = 256, height: Int = 192, gray: UInt8 = 128) -> CGImage {
        var pixels = [UInt8](repeating: gray, count: width * height * 4)
        for i in stride(from: 3, to: pixels.count, by: 4) { pixels[i] = 255 }
        let cs = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        return ctx.makeImage()!
    }

    private struct MockPhotoSource: PhotoSourceService {
        let folderScanner = FolderScanner(maxConcurrentFiles: 8)

        func currentAccessState() -> LibraryAccessState { .notDetermined }
        func requestAccess() async -> LibraryAccessState { .authorized }
        func fetchAlbums() async throws -> [LibraryAlbum] {
            [LibraryAlbum(id: "mock-raw", title: "RAW", estimatedCount: 12, isSmartAlbum: true, systemImage: "camera.aperture")]
        }
        func fetchAlbumAssets(albumID: String, limit: Int) async throws -> [PhotoAsset] { [] }
        func scanFolder(url: URL) async throws -> [PhotoAsset] {
            try await folderScanner.scan(folderURL: url)
        }
        func loadThumbnail(
            for asset: PhotoAsset,
            maxPixelSize: Int,
            fastFormat: Bool,
            allowNetworkAccess: Bool
        ) async throws -> CGImage {
            _ = (asset, fastFormat, allowNetworkAccess)
            return makePlaceholderImage(width: min(maxPixelSize, 256), height: min(maxPixelSize, 192))
        }
    }

    private final class MockImageRenderer: ImageRenderService, @unchecked Sendable {
        private let lock = NSLock()
        private var cache: [String: RenderedFrame] = [:]

        func isHardwareAccelerated() -> Bool { false }
        func cachedFrame(for asset: PhotoAsset, minimumTier: FrameQualityTier) -> RenderedFrame? {
            lock.withLock {
                if let existing = cache[asset.id], existing.tier >= minimumTier {
                    return existing
                }
                return nil
            }
        }
        func uploadPreview(_ cgImage: CGImage) async throws -> RenderedFrame {
            RenderedFrame(
                backendObject: cgImage,
                previewCGImage: cgImage,
                pixelWidth: cgImage.width,
                pixelHeight: cgImage.height,
                isFullSensor: false,
                tier: .thumbnail
            )
        }
        func decodeScrubPreviewFrame(for asset: PhotoAsset, maxPixelSize: Int) async throws -> RenderedFrame {
            let w = min(maxPixelSize, asset.metadata.pixelWidth ?? 1600)
            let h = min(maxPixelSize, asset.metadata.pixelHeight ?? 1200)
            let img = makePlaceholderImage(width: 256, height: 192)
            let frame = RenderedFrame(
                backendObject: img,
                previewCGImage: img,
                pixelWidth: w,
                pixelHeight: h,
                isFullSensor: false,
                tier: .fastScrub
            )
            lock.withLock {
                if let cur = cache[asset.id], cur.tier > .fastScrub {
                    return
                }
                cache[asset.id] = frame
            }
            return frame
        }
        func decodeFrame(
            for asset: PhotoAsset,
            fullSensor: Bool,
            onDownloadProgress: (@Sendable (Double) -> Void)?
        ) async throws -> (frame: RenderedFrame, updatedMetadata: EXIFMetadata?, resolvedFilename: String?) {
            _ = onDownloadProgress
            let w = asset.metadata.pixelWidth ?? 1600
            let h = asset.metadata.pixelHeight ?? 1200
            let img = makePlaceholderImage(width: 256, height: 192)
            let frame = RenderedFrame(
                backendObject: img,
                previewCGImage: img,
                pixelWidth: w,
                pixelHeight: h,
                isFullSensor: fullSensor,
                tier: fullSensor ? .fullSensor : .working4K
            )
            lock.withLock { cache[asset.id] = frame }
            return (frame, nil, nil)
        }
        func prefetchNeighbors(
            center: PhotoAsset,
            orderedNeighbors: [PhotoAsset],
            scrubPixelSize: Int,
            promoteAdjacentTo4K: Bool
        ) {
            _ = (center, promoteAdjacentTo4K)
            let img = makePlaceholderImage(width: 256, height: 192)
            lock.withLock {
                for neighbor in orderedNeighbors where cache[neighbor.id] == nil {
                    cache[neighbor.id] = RenderedFrame(
                        backendObject: img,
                        previewCGImage: img,
                        pixelWidth: min(scrubPixelSize, neighbor.metadata.pixelWidth ?? 1600),
                        pixelHeight: min(scrubPixelSize, neighbor.metadata.pixelHeight ?? 1200),
                        isFullSensor: false,
                        tier: .fastScrub
                    )
                }
            }
        }
        func clearCaches() {
            lock.withLock { cache.removeAll() }
        }
    }

    private struct MockFocusStacker: FocusStackService {
        func mergeFocusStack(
            _ request: FocusStackRequest,
            onProgress: @Sendable (FocusStackStage, Double) -> Void
        ) async throws -> FocusStackResult {
            onProgress(.fusing, 1.0)
            let img = makePlaceholderImage(width: 640, height: 480, gray: 160)
            return FocusStackResult(
                groupID: request.groupID,
                fusedImage: img,
                coverageMapImage: img,
                referencePreviewImage: img,
                fusedSliceCount: max(1, request.assets.count - request.excludedAssetIDs.count),
                elapsedSeconds: 0.05
            )
        }
    }

    private struct MockPanoramaStitcher: PanoramaService {
        func stitchPanorama(
            _ request: PanoramaRequest,
            onProgress: @Sendable (String, Double) -> Void
        ) async throws -> PanoramaResult {
            onProgress("Blending", 1.0)
            let img = makePlaceholderImage(width: 960, height: 320, gray: 150)
            let diag = makePlaceholderImage(width: 960, height: 320, gray: 92)
            return PanoramaResult(
                groupID: request.groupID,
                stitchedImage: img,
                resolvedProjection: request.projection == .auto ? .cylindrical : request.projection,
                pixelWidth: 960,
                pixelHeight: 320,
                elapsedSeconds: 0.05,
                alignmentMapImage: diag,
                matchedFeatureCount: max(12, request.assets.count * 24)
            )
        }
    }

    private final class MockSpeciesID: SpeciesIDService, @unchecked Sendable {
        private let lock = NSLock()
        private var keys: [OnlineVerifierKind: String] = [:]

        func loadAPIKey(for provider: OnlineVerifierKind) -> String? {
            lock.withLock { keys[provider] }
        }

        func saveAPIKey(_ apiKey: String?, for provider: OnlineVerifierKind) throws {
            lock.withLock {
                if let apiKey, !apiKey.isEmpty {
                    keys[provider] = apiKey
                } else {
                    keys.removeValue(forKey: provider)
                }
            }
        }
        func modelPackStatus() async -> ModelPackStatus { .notInstalled }
        func importLocalModelPack(from directoryURL: URL) async throws -> ModelPackStatus {
            .ready(version: "bioclip-2.5-local", aneOpFraction: 1.0, storagePath: directoryURL.path)
        }
        func downloadModelPack(from manifestURL: URL, onProgress: @Sendable (Double) -> Void) async throws -> ModelPackStatus {
            onProgress(1.0)
            return .ready(version: "bioclip-2.5", aneOpFraction: 1.0, storagePath: manifestURL.path)
        }
        func identifySpecies(
            for asset: PhotoAsset,
            preview: CGImage,
            neighborAssets: [PhotoAsset]
        ) async throws -> SpeciesPrediction {
            _ = (asset, preview, neighborAssets)
            return SpeciesPrediction(
                primary: SpeciesCandidate(
                    commonName: "American Kestrel",
                    scientificName: "Falco sparverius",
                    taxonomicGroup: "Birds",
                    familyName: "Falconidae",
                    rank: .species,
                    confidence: 0.94,
                    localObservationCount: 412,
                    isWildlife: true
                ),
                alternatives: [
                    SpeciesCandidate(
                        commonName: "Merlin",
                        scientificName: "Falco columbarius",
                        taxonomicGroup: "Birds",
                        familyName: "Falconidae",
                        rank: .species,
                        confidence: 0.04,
                        localObservationCount: 95,
                        isWildlife: true
                    )
                ],
                subjectBoundingBox: NormalizedBoundingBox(x: 0.24, y: 0.18, width: 0.48, height: 0.56)
            )
        }
        func detectPrimarySubjectBox(in preview: CGImage) async -> NormalizedBoundingBox? {
            _ = preview
            return NormalizedBoundingBox(x: 0.24, y: 0.18, width: 0.48, height: 0.56)
        }
        func verifyOnline(
            asset: PhotoAsset,
            crop: CGImage,
            offlinePrediction: SpeciesPrediction,
            provider: OnlineVerifierKind,
            apiKey: String,
            includeCoarseLocation: Bool
        ) async throws -> SpeciesPrediction {
            SpeciesPrediction(
                primary: offlinePrediction.primary,
                alternatives: offlinePrediction.alternatives,
                hasOverconfidenceWarning: false,
                isOutOfRangeOrCaptiveWarning: false,
                diagnosticNote: "Verified rufous back/tail and dual dark malar stripes characteristic of Falco sparverius.",
                isOnlineVerified: true
            )
        }
    }

    private struct MockExporter: LibraryExportService {
        func export(
            _ request: ExportRequest,
            onProgress: @Sendable (Double) -> Void
        ) async throws -> ExportResult {
            onProgress(1.0)
            return ExportResult(
                exportedAssetCount: request.pickedAssets.count,
                exportedMasterCount: request.mergedMasters.count,
                syncedFavoriteCount: 0,
                destinationSummary: "Mock Export"
            )
        }
        func setApplePhotosFavorite(localIdentifier: String, isFavorite: Bool) async throws {}
    }

    /// Creates a fast, self-contained mock `KestrelServices` container backed by a temporary SQLite catalog.
    public static func make() -> KestrelServices {
        KestrelServices(
            photoSource: MockPhotoSource(),
            imageRenderer: MockImageRenderer(),
            grouper: BaselineGroupingService(),
            focusStacker: MockFocusStacker(),
            panoramaStitcher: MockPanoramaStitcher(),
            speciesID: MockSpeciesID(),
            exporter: MockExporter(),
            catalogProvider: {
                let tmp = FileManager.default.temporaryDirectory
                    .appendingPathComponent("kestrel-mock-\(UUID().uuidString)/catalog.sqlite")
                return try SidecarCatalog(databaseURL: tmp)
            }
        )
    }
}
