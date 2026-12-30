import CoreGraphics
import Foundation
import simd

// MARK: - Workspace & Library DTOs

/// Top-level workspace view modes controlled by the centered macOS toolbar switcher (`⌘1` / `G`, `⌘2`, `⌘3`).
public enum WorkspaceMode: String, CaseIterable, Identifiable, Sendable {
    case gallery = "Gallery"
    case loupe = "Loupe"
    case insights = "Insights"

    public var id: String { rawValue }

    /// SF Symbol representing each workspace mode in the unified toolbar.
    public var systemImage: String {
        switch self {
        case .gallery: return "square.grid.3x3"
        case .loupe: return "viewfinder"
        case .insights: return "chart.bar.xaxis"
        }
    }
}

/// Pure-domain representation of an Apple Photos album (decouples `KestrelUI` from `PhotoKit`).
public struct LibraryAlbum: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let title: String
    public let estimatedCount: Int
    public let isSmartAlbum: Bool
    public let systemImage: String

    /// Creates a domain album summary.
    ///
    /// Args:
    ///   id: Underlying PhotoKit `localIdentifier` or source key.
    ///   title: Localized display title.
    ///   estimatedCount: Fast `O(1)` asset count.
    ///   isSmartAlbum: Whether this is a system Smart Album (Recents, RAW, Favorites, Panoramas).
    ///   systemImage: SF Symbol name for sidebar rows.
    public init(id: String, title: String, estimatedCount: Int, isSmartAlbum: Bool, systemImage: String) {
        self.id = id
        self.title = title
        self.estimatedCount = estimatedCount
        self.isSmartAlbum = isSmartAlbum
        self.systemImage = systemImage
    }
}

/// Pure-domain photo library authorization state (decouples `KestrelUI` from `PhotoKit`).
public enum LibraryAccessState: String, Equatable, Codable, Sendable {
    case notDetermined
    case authorized
    case limited
    case denied
    case restricted

    /// Whether Kestrel can currently read albums and photo assets from the library.
    public var canRead: Bool {
        self == .authorized || self == .limited
    }
}

// MARK: - Opaque GPU Frame & Viewport Seam

/// Opaque, concurrency-safe handle to a decoded GPU texture or rendered image buffer.
///
/// Allows `KestrelUI` to hold and pass rendered frames without importing `Metal` or `KestrelCompute`.
public struct RenderedFrame: @unchecked Sendable {
    /// Underlying backend object (e.g., `MTLTexture` in `KestrelCompute` or `CGImage` in mocks).
    public let backendObject: AnyObject
    public let previewCGImage: CGImage?
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let isFullSensor: Bool

    /// Creates an opaque rendered frame handle.
    ///
    /// Args:
    ///   backendObject: Backend texture or image instance.
    ///   previewCGImage: Optional CoreGraphics image representation for non-Metal fallback viewports.
    ///   pixelWidth: Decoded frame width in pixels.
    ///   pixelHeight: Decoded frame height in pixels.
    ///   isFullSensor: `true` when decoded at full 1:1 native sensor resolution without downscaling.
    public init(
        backendObject: AnyObject,
        previewCGImage: CGImage? = nil,
        pixelWidth: Int,
        pixelHeight: Int,
        isFullSensor: Bool
    ) {
        self.backendObject = backendObject
        self.previewCGImage = previewCGImage
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.isFullSensor = isFullSensor
    }
}

// MARK: - Focus Stacking Contracts (Phase 2)

/// Execution stages reported by `FocusStackService` during multi-slice fusion.
public enum FocusStackStage: String, Sendable {
    case decoding = "Decoding RAW Slices"
    case aligning = "Aligning Slices"
    case fusing = "Laplacian Pyramid Fusion"
    case encoding = "Finalizing Master"
}

/// Preview inspection modes after merging a focus stack on the canvas.
public enum FocusStackPreviewMode: String, CaseIterable, Identifiable, Sendable {
    case result = "Result"
    case split = "Split"
    case coverageMap = "Source Map"

    public var id: String { rawValue }
}

/// Parameters for merging a focus-bracket group on Apple Silicon Metal.
public struct FocusStackRequest: Sendable {
    public let groupID: String
    public let assets: [PhotoAsset]
    public let excludedAssetIDs: Set<String>
    public let referenceAssetID: String?
    public let maxWorkingDimension: Int?

    /// Creates a focus-stack merge request.
    ///
    /// Args:
    ///   groupID: Identifier of the focus-bracket `PhotoGroup`.
    ///   assets: Ordered bracket frames.
    ///   excludedAssetIDs: Slice IDs toggled off by the user (e.g., wind-blurred frames).
    ///   referenceAssetID: Optional anchor slice ID (defaults to middle slice).
    ///   maxWorkingDimension: Optional pixel cap (`nil` fuses full sensor resolution).
    public init(
        groupID: String,
        assets: [PhotoAsset],
        excludedAssetIDs: Set<String> = [],
        referenceAssetID: String? = nil,
        maxWorkingDimension: Int? = nil
    ) {
        self.groupID = groupID
        self.assets = assets
        self.excludedAssetIDs = excludedAssetIDs
        self.referenceAssetID = referenceAssetID
        self.maxWorkingDimension = maxWorkingDimension
    }
}

/// Output produced by `FocusStackService` after fusing a focus bracket.
public struct FocusStackResult: @unchecked Sendable {
    public let groupID: String
    public let fusedImage: CGImage
    public let coverageMapImage: CGImage?
    public let referencePreviewImage: CGImage?
    public let fusedSliceCount: Int
    public let elapsedSeconds: Double

    /// Creates a focus-stack result container.
    public init(
        groupID: String,
        fusedImage: CGImage,
        coverageMapImage: CGImage?,
        referencePreviewImage: CGImage?,
        fusedSliceCount: Int,
        elapsedSeconds: Double
    ) {
        self.groupID = groupID
        self.fusedImage = fusedImage
        self.coverageMapImage = coverageMapImage
        self.referencePreviewImage = referencePreviewImage
        self.fusedSliceCount = fusedSliceCount
        self.elapsedSeconds = elapsedSeconds
    }
}

// MARK: - Panorama Stitching Contracts (Phase 3)

/// Supported geometric projections for panorama stitching.
public enum PanoramaProjection: String, CaseIterable, Identifiable, Codable, Sendable {
    case auto = "Auto"
    case planar = "Planar"
    case cylindrical = "Cylindrical"
    case spherical = "Spherical"

    public var id: String { rawValue }
}

/// Parameters for stitching a multi-frame panorama sweep on Metal.
public struct PanoramaRequest: Sendable {
    public let groupID: String
    public let assets: [PhotoAsset]
    public let projection: PanoramaProjection
    public let horizonAngleDegrees: Double
    public let autoCrop: Bool
    public let maxWorkingDimension: Int?

    /// Creates a panorama stitch request.
    public init(
        groupID: String,
        assets: [PhotoAsset],
        projection: PanoramaProjection = .auto,
        horizonAngleDegrees: Double = 0.0,
        autoCrop: Bool = true,
        maxWorkingDimension: Int? = nil
    ) {
        self.groupID = groupID
        self.assets = assets
        self.projection = projection
        self.horizonAngleDegrees = horizonAngleDegrees
        self.autoCrop = autoCrop
        self.maxWorkingDimension = maxWorkingDimension
    }
}

/// Output produced by `PanoramaService` after stitching a panorama sweep.
public struct PanoramaResult: @unchecked Sendable {
    public let groupID: String
    public let stitchedImage: CGImage
    public let resolvedProjection: PanoramaProjection
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let elapsedSeconds: Double

    /// Creates a stitched panorama result.
    public init(
        groupID: String,
        stitchedImage: CGImage,
        resolvedProjection: PanoramaProjection,
        pixelWidth: Int,
        pixelHeight: Int,
        elapsedSeconds: Double
    ) {
        self.groupID = groupID
        self.stitchedImage = stitchedImage
        self.resolvedProjection = resolvedProjection
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.elapsedSeconds = elapsedSeconds
    }
}

// MARK: - Wildlife Species Identification Contracts (Phase 4)

/// Taxonomic specificity level produced after calibrated `70%` confidence roll-up.
public enum TaxonomicRank: String, Codable, CaseIterable, Sendable {
    case species
    case genus
    case family
    case order
    case classRank = "class"
    case kingdom
}

/// Single ranked wildlife taxon candidate.
public struct SpeciesCandidate: Identifiable, Hashable, Codable, Sendable {
    public var id: String { "\(rank.rawValue):\(scientificName)" }
    public let commonName: String
    public let scientificName: String
    public let taxonomicGroup: String
    public let familyName: String?
    public let rank: TaxonomicRank
    public let confidence: Double
    public let localObservationCount: Int?
    public let isWildlife: Bool

    /// Reference URL to public read-only iNaturalist taxon search page.
    public var iNaturalistReferenceURL: URL? {
        guard isWildlife, !scientificName.isEmpty else { return nil }
        var comps = URLComponents(string: "https://www.inaturalist.org/taxa/search")
        comps?.queryItems = [URLQueryItem(name: "q", value: scientificName)]
        return comps?.url
    }

    /// Creates a species or higher-taxon candidate.
    public init(
        commonName: String,
        scientificName: String,
        taxonomicGroup: String,
        familyName: String? = nil,
        rank: TaxonomicRank = .species,
        confidence: Double,
        localObservationCount: Int? = nil,
        isWildlife: Bool = true
    ) {
        self.commonName = commonName
        self.scientificName = scientificName
        self.taxonomicGroup = taxonomicGroup
        self.familyName = familyName
        self.rank = rank
        self.confidence = confidence
        self.localObservationCount = localObservationCount
        self.isWildlife = isWildlife
    }
}

/// Full offline (and optional online-verified) wildlife identification verdict for an asset or burst.
public struct SpeciesPrediction: Hashable, Codable, Sendable {
    public let primary: SpeciesCandidate
    public let alternatives: [SpeciesCandidate]
    public let hasOverconfidenceWarning: Bool
    public let isOutOfRangeOrCaptiveWarning: Bool
    public let diagnosticNote: String?
    public let isOnlineVerified: Bool

    /// Creates a species prediction result.
    public init(
        primary: SpeciesCandidate,
        alternatives: [SpeciesCandidate] = [],
        hasOverconfidenceWarning: Bool = true,
        isOutOfRangeOrCaptiveWarning: Bool = false,
        diagnosticNote: String? = nil,
        isOnlineVerified: Bool = false
    ) {
        self.primary = primary
        self.alternatives = alternatives
        self.hasOverconfidenceWarning = hasOverconfidenceWarning
        self.isOutOfRangeOrCaptiveWarning = isOutOfRangeOrCaptiveWarning
        self.diagnosticNote = diagnosticNote
        self.isOnlineVerified = isOnlineVerified
    }
}

/// Lifecycle state of the on-demand 4-part split BioCLIP 2.5 Core ML model pack.
public enum ModelPackStatus: Equatable, Sendable {
    case notInstalled
    case installing(stage: String, progress: Double)
    case ready(version: String, aneOpFraction: Double, storagePath: String)
    case failed(String)

    public var isReady: Bool {
        if case .ready = self { return true }
        return false
    }
}

/// Supported strict opt-in online species verification providers (ADR-005).
public enum OnlineVerifierKind: String, CaseIterable, Identifiable, Codable, Sendable {
    case visionLLM = "Candidate-Grounded Vision-LLM (BYO Key)"
    case plantNet = "Pl@ntNet Flora API (BYO Key)"

    public var id: String { rawValue }
}

// MARK: - Export & Apple Photos Write-Back Contracts (Phases 1 & 5)

/// Master image encoding format for merged stacks, panoramas, and rendered exports.
public enum ExportMasterFormat: String, CaseIterable, Identifiable, Codable, Sendable {
    case heif10Bit = "10-bit HEIF (Recommended)"
    case tiff16Bit = "16-bit TIFF"
    case jpegFull = "Full-Quality JPEG"

    public var id: String { rawValue }
}

/// Target destination when exporting keepers and merged masters.
public enum ExportDestination: Equatable, Sendable {
    case applePhotosAlbum(albumTitle: String)
    case localDirectory(URL)
}

/// In-memory merged master (Focus Stack or Panorama) queued for export/import.
public struct MergedMasterExportItem: @unchecked Sendable {
    public let title: String
    public let cgImage: CGImage
    public let referenceAsset: PhotoAsset?
    public let keywords: [String]
    public let caption: String?

    /// Creates a merged master export payload.
    public init(
        title: String,
        cgImage: CGImage,
        referenceAsset: PhotoAsset? = nil,
        keywords: [String] = [],
        caption: String? = nil
    ) {
        self.title = title
        self.cgImage = cgImage
        self.referenceAsset = referenceAsset
        self.keywords = keywords
        self.caption = caption
    }
}

/// Batch request for exporting picked RAWs and merged masters to Apple Photos or disk.
public struct ExportRequest: Sendable {
    public let pickedAssets: [PhotoAsset]
    public let mergedMasters: [MergedMasterExportItem]
    public let destination: ExportDestination
    public let masterFormat: ExportMasterFormat
    public let syncFavoritesToExistingPhotos: Bool

    /// Creates an export request.
    public init(
        pickedAssets: [PhotoAsset],
        mergedMasters: [MergedMasterExportItem] = [],
        destination: ExportDestination,
        masterFormat: ExportMasterFormat = .heif10Bit,
        syncFavoritesToExistingPhotos: Bool = true
    ) {
        self.pickedAssets = pickedAssets
        self.mergedMasters = mergedMasters
        self.destination = destination
        self.masterFormat = masterFormat
        self.syncFavoritesToExistingPhotos = syncFavoritesToExistingPhotos
    }
}

/// Summary returned after an export/ingest batch finishes.
public struct ExportResult: Equatable, Sendable {
    public let exportedAssetCount: Int
    public let exportedMasterCount: Int
    public let syncedFavoriteCount: Int
    public let destinationSummary: String

    /// Creates an export summary result.
    public init(
        exportedAssetCount: Int,
        exportedMasterCount: Int,
        syncedFavoriteCount: Int = 0,
        destinationSummary: String
    ) {
        self.exportedAssetCount = exportedAssetCount
        self.exportedMasterCount = exportedMasterCount
        self.syncedFavoriteCount = syncedFavoriteCount
        self.destinationSummary = destinationSummary
    }
}

// MARK: - Frozen Backend Service Protocols

/// Abstracts Apple Photos (`PhotoKit`) and local folder indexing + Tier 1 thumbnail loading.
public protocol PhotoSourceService: Sendable {
    func currentAccessState() -> LibraryAccessState
    func requestAccess() async -> LibraryAccessState
    func fetchAlbums() async throws -> [LibraryAlbum]
    func fetchAlbumAssets(albumID: String, limit: Int) async throws -> [PhotoAsset]
    func scanFolder(url: URL) async throws -> [PhotoAsset]
    func loadThumbnail(
        for asset: PhotoAsset,
        maxPixelSize: Int,
        fastFormat: Bool,
        allowNetworkAccess: Bool
    ) async throws -> CGImage
}

public extension PhotoSourceService {
    /// Convenience overload permitting iCloud network thumbnail fetches for interactive UI surfaces.
    func loadThumbnail(for asset: PhotoAsset, maxPixelSize: Int, fastFormat: Bool) async throws -> CGImage {
        try await loadThumbnail(
            for: asset,
            maxPixelSize: maxPixelSize,
            fastFormat: fastFormat,
            allowNetworkAccess: true
        )
    }
}

/// Abstracts Tier 1 preview upload and Tier 2 16-bit GPU RAW demosaicing into opaque `RenderedFrame` handles.
public protocol ImageRenderService: Sendable {
    func isHardwareAccelerated() -> Bool
    func uploadPreview(_ cgImage: CGImage) async throws -> RenderedFrame
    func decodeFrame(
        for asset: PhotoAsset,
        fullSensor: Bool,
        onDownloadProgress: (@Sendable (Double) -> Void)?
    ) async throws -> (frame: RenderedFrame, updatedMetadata: EXIFMetadata?, resolvedFilename: String?)
    func clearCaches()
}

/// Abstracts multi-signal group detection, subject-aware burst ranking, and manual group edits.
public protocol GroupingService: Sendable {
    func classifyGroups(
        assets: [PhotoAsset],
        maxBurstGapSeconds: TimeInterval,
        loadPreview: (@Sendable (PhotoAsset) async throws -> CGImage)?
    ) async -> [PhotoGroup]

    func rankBursts(
        assets: [PhotoAsset],
        groups: [PhotoGroup],
        loadPreview: @Sendable (PhotoAsset) async throws -> CGImage
    ) async -> (groups: [PhotoGroup], scores: [String: Double])

    func splitGroup(_ group: PhotoGroup, beforeAssetID: String) -> [PhotoGroup]
    func mergeGroups(_ selectedGroups: [PhotoGroup], as kind: GroupKind?) -> PhotoGroup?
    func reclassifyGroup(_ group: PhotoGroup, to kind: GroupKind) -> PhotoGroup
}

/// Abstracts Apple Silicon Metal focus-bracket alignment and streaming pyramid fusion (Phase 2).
public protocol FocusStackService: Sendable {
    func mergeFocusStack(
        _ request: FocusStackRequest,
        onProgress: @Sendable (FocusStackStage, Double) -> Void
    ) async throws -> FocusStackResult
}

/// Abstracts Apple Silicon Metal panorama registration, projection, gain compensation, and multi-band blending (Phase 3).
public protocol PanoramaService: Sendable {
    func stitchPanorama(
        _ request: PanoramaRequest,
        onProgress: @Sendable (String, Double) -> Void
    ) async throws -> PanoramaResult
}

/// Abstracts offline 4-part BioCLIP 2.5 ANE species classification, model-pack management, and opt-in online verification (Phase 4).
public protocol SpeciesIDService: Sendable {
    func modelPackStatus() async -> ModelPackStatus
    func importLocalModelPack(from directoryURL: URL) async throws -> ModelPackStatus
    func downloadModelPack(
        from manifestURL: URL,
        onProgress: @Sendable (Double) -> Void
    ) async throws -> ModelPackStatus
    func identifySpecies(
        for asset: PhotoAsset,
        preview: CGImage,
        neighborAssets: [PhotoAsset]
    ) async throws -> SpeciesPrediction
    func verifyOnline(
        asset: PhotoAsset,
        crop: CGImage,
        offlinePrediction: SpeciesPrediction,
        provider: OnlineVerifierKind,
        apiKey: String,
        includeCoarseLocation: Bool
    ) async throws -> SpeciesPrediction
    func loadAPIKey(for provider: OnlineVerifierKind) -> String?
    func saveAPIKey(_ apiKey: String?, for provider: OnlineVerifierKind) throws
}

/// Abstracts non-destructive export to Apple Photos (`PhotoKit`) or disk folders, bi-directional Favorite write-back,
/// and safe reversible deletion (Apple Photos Recently Deleted / macOS Finder Trash).
public protocol LibraryExportService: Sendable {
    func export(
        _ request: ExportRequest,
        onProgress: @Sendable (Double) -> Void
    ) async throws -> ExportResult

    func setApplePhotosFavorite(localIdentifier: String, isFavorite: Bool) async throws

    /// Moves Apple Photos assets to Recently Deleted via `PHAssetChangeRequest.deleteAssets`
    /// and local files to macOS Trash via `FileManager.trashItem`, returning the count deleted.
    func deleteAssets(_ assets: [PhotoAsset]) async throws -> Int
}

public extension LibraryExportService {
    func deleteAssets(_ assets: [PhotoAsset]) async throws -> Int {
        assets.count
    }
}

/// Dependency injection container holding all backend services consumed by `KestrelUI`.
public struct KestrelServices: Sendable {
    public var photoSource: any PhotoSourceService
    public var imageRenderer: any ImageRenderService
    public var grouper: any GroupingService
    public var focusStacker: any FocusStackService
    public var panoramaStitcher: any PanoramaService
    public var speciesID: any SpeciesIDService
    public var exporter: any LibraryExportService
    public var catalogProvider: @Sendable () async throws -> SidecarCatalog

    /// Creates a complete `KestrelServices` dependency container.
    public init(
        photoSource: any PhotoSourceService,
        imageRenderer: any ImageRenderService,
        grouper: any GroupingService,
        focusStacker: any FocusStackService,
        panoramaStitcher: any PanoramaService,
        speciesID: any SpeciesIDService,
        exporter: any LibraryExportService,
        catalogProvider: @escaping @Sendable () async throws -> SidecarCatalog
    ) {
        self.photoSource = photoSource
        self.imageRenderer = imageRenderer
        self.grouper = grouper
        self.focusStacker = focusStacker
        self.panoramaStitcher = panoramaStitcher
        self.speciesID = speciesID
        self.exporter = exporter
        self.catalogProvider = catalogProvider
    }
}
