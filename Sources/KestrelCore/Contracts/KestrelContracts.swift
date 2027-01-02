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

/// Sections inside the native macOS `Kestrel Help` reference window (`Help → Kestrel Help` / `⌘?`),
/// designed per Apple's Human Interface Guidelines (https://developer.apple.com/design/human-interface-guidelines/offering-help).
public enum KestrelHelpTopic: String, CaseIterable, Identifiable, Codable, Sendable {
    case quickTriage = "Quick Triage & Staged Trash"
    case loupeAndCompare = "Loupe, 1:1 Zoom & Compare"
    case focusStacking = "Focus Stacking"
    case panoramaStitching = "Panorama Stitching"
    case wildlifeSpeciesID = "Wildlife & Plant ID"
    case storageAndMasters = "Apple Photos & Kestrel Masters"
    case keyboardShortcuts = "Keyboard Shortcuts"
    case systemDiagnostics = "System & Memory Diagnostics"

    public var id: String { rawValue }

    /// SF Symbol displayed in the `Kestrel Help` sidebar and topic headers.
    public var systemImage: String {
        switch self {
        case .quickTriage: return "checkmark.seal"
        case .loupeAndCompare: return "plus.magnifyingglass"
        case .focusStacking: return "camera.metering.multispot"
        case .panoramaStitching: return "pano.fill"
        case .wildlifeSpeciesID: return "sparkles"
        case .storageAndMasters: return "photo.stack"
        case .keyboardShortcuts: return "command"
        case .systemDiagnostics: return "cpu"
        }
    }

    /// Concise one-line summary shown beneath the topic title.
    public var subtitle: String {
        switch self {
        case .quickTriage:
            return "Single-key culling, Keep Only This burst pruning, and single-prompt Staged Apple Photos Trash."
        case .loupeAndCompare:
            return "Cursor-anchored 1:1 RAW inspection, two-finger trackpad panning, Focus Peaking, and synced 2-Up Compare."
        case .focusStacking:
            return "Guided-Filter Natural vs. Multi-Scale Detailed pyramid fusion, slice selection, and Source Coverage Maps."
        case .panoramaStitching:
            return "Full-sensor 2-pass column streaming, projections, Horizon & Boundary Warp, and Alignment & RANSAC Seams."
        case .wildlifeSpeciesID:
            return "100% Apple Neural Engine offline BioCLIP 2.5 identification, subject bounding boxes, and ⌘F biological search."
        case .storageAndMasters:
            return "Non-destructive RAW guarantees, WAL SQLite sidecar catalog, and automatic Kestrel Masters saving."
        case .keyboardShortcuts:
            return "Complete macOS keyboard reference across Gallery, Loupe, 2-Up Compare, and Insights."
        case .systemDiagnostics:
            return "Live Apple Silicon Metal GPU, Neural Engine pack, Unified Memory Watchdog, and cache controls."
        }
    }

    /// Lowercase domain keywords enabling instant search filtering inside `Kestrel Help`.
    public var searchKeywords: [String] {
        switch self {
        case .quickTriage:
            return ["favorite", "cull", "keep only this", "burst", "delete", "trash", "staged", "undo", "redo", "multi-select", "shift", "command"]
        case .loupeAndCompare:
            return ["loupe", "zoom", "1:1", "100%", "pinch", "pan", "trackpad", "compare", "2-up", "focus peaking", "raw", "scrub", "arrow keys"]
        case .focusStacking:
            return ["focus stack", "macro", "natural", "detailed", "depth map", "pyramid", "bokeh", "slice", "include", "split", "source map", "coverage"]
        case .panoramaStitching:
            return ["panorama", "stitch", "projection", "auto", "planar", "cylindrical", "spherical", "horizon", "boundary warp", "auto-crop", "alignment", "seams", "ransac", "not a pano", "resolution", "tiff"]
        case .wildlifeSpeciesID:
            return ["wildlife", "species", "animal", "bird", "plant", "family", "genus", "bioclip", "neural engine", "ane", "model pack", "bounding box", "identify", "search", "confidence"]
        case .storageAndMasters:
            return ["apple photos", "folder", "kestrel masters", "auto-save", "export", "heic", "tiff", "jpeg", "xmp", "non-destructive", "sqlite", "catalog"]
        case .keyboardShortcuts:
            return ["keyboard", "shortcut", "hotkey", "cheat sheet", "key", "escape", "delete", "space"]
        case .systemDiagnostics:
            return ["memory", "ram", "gpu", "metal", "ane", "cache", "texture", "watchdog", "diagnostics", "reset", "troubleshooting"]
        }
    }
}

/// Read-only snapshot of live Metal GPU and `TextureCache` telemetry surfaced in `Kestrel Help → System & Memory Diagnostics`
/// without exposing `Metal` or `KestrelCompute` types to `KestrelUI`.
public struct KestrelRenderDiagnostics: Sendable, Equatable {
    public let gpuDeviceName: String
    public let isHardwareAccelerated: Bool
    public let textureCacheBytes: Int
    public let textureCacheMaxBytes: Int
    public let textureCacheEntryCount: Int

    /// Creates a render diagnostics snapshot.
    public init(
        gpuDeviceName: String,
        isHardwareAccelerated: Bool,
        textureCacheBytes: Int,
        textureCacheMaxBytes: Int,
        textureCacheEntryCount: Int
    ) {
        self.gpuDeviceName = gpuDeviceName
        self.isHardwareAccelerated = isHardwareAccelerated
        self.textureCacheBytes = textureCacheBytes
        self.textureCacheMaxBytes = textureCacheMaxBytes
        self.textureCacheEntryCount = textureCacheEntryCount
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

/// Resolution and decode quality tier of a `RenderedFrame` for sub-8 ms arrow-key scrubbing.
public enum FrameQualityTier: Int, Comparable, Sendable {
    /// Small thumbnail (`<= 640 px`) uploaded as a last-resort preview.
    case thumbnail = 0
    /// Fast `1600–2048 px` embedded RAW JPEG or preheated PhotoKit Display P3 `.bgra8Unorm` texture (`< 8 ms`).
    case fastScrub = 1
    /// Working `4096 px` 10-bit Display P3 `.bgr10a2Unorm` mipmapped GPU texture.
    case working4K = 2
    /// Full native `1:1` sensor-resolution 10-bit Display P3 `.bgr10a2Unorm` GPU texture.
    case fullSensor = 3

    public static func < (lhs: FrameQualityTier, rhs: FrameQualityTier) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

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
    public let tier: FrameQualityTier

    /// Creates an opaque rendered frame handle.
    ///
    /// Args:
    ///   backendObject: Backend texture or image instance.
    ///   previewCGImage: Optional CoreGraphics image representation for non-Metal fallback viewports.
    ///   pixelWidth: Decoded frame width in pixels.
    ///   pixelHeight: Decoded frame height in pixels.
    ///   isFullSensor: `true` when decoded at full 1:1 native sensor resolution without downscaling.
    ///   tier: Resolution quality tier (defaults to `.fullSensor` when `isFullSensor == true`, else `.working4K`).
    public init(
        backendObject: AnyObject,
        previewCGImage: CGImage? = nil,
        pixelWidth: Int,
        pixelHeight: Int,
        isFullSensor: Bool,
        tier: FrameQualityTier? = nil
    ) {
        self.backendObject = backendObject
        self.previewCGImage = previewCGImage
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.isFullSensor = isFullSensor
        self.tier = tier ?? (isFullSensor ? .fullSensor : .working4K)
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

/// Native Apple Silicon Metal focus-fusion algorithm selection.
public enum FocusStackMode: String, CaseIterable, Identifiable, Codable, Sendable {
    /// Guided-Filter continuous depth surface (`Method B` / `DMap`): preserves single-slice bokeh smoothness and zero noise buildup.
    case natural = "Natural"
    /// Multi-scale edge-aware linear pyramid (`Method C` / `PMax`): sharpest for intersecting bristles, twigs, and complex 3D macro.
    case detailed = "Detailed"

    public var id: String { rawValue }
}

/// Parameters for merging a focus-bracket group on Apple Silicon Metal.
public struct FocusStackRequest: Sendable {
    public let groupID: String
    public let assets: [PhotoAsset]
    public let excludedAssetIDs: Set<String>
    public let referenceAssetID: String?
    public let maxWorkingDimension: Int?
    public let mode: FocusStackMode

    /// Creates a focus-stack merge request.
    ///
    /// Args:
    ///   groupID: Identifier of the focus-bracket `PhotoGroup`.
    ///   assets: Ordered bracket frames.
    ///   excludedAssetIDs: Slice IDs toggled off by the user (e.g., wind-blurred frames).
    ///   referenceAssetID: Optional anchor slice ID (defaults to middle slice).
    ///   maxWorkingDimension: Optional pixel cap (`nil` fuses full sensor resolution).
    ///   mode: Fusion algorithm (`.natural` Guided-Filter Depth Map or `.detailed` Linear Pyramid).
    public init(
        groupID: String,
        assets: [PhotoAsset],
        excludedAssetIDs: Set<String> = [],
        referenceAssetID: String? = nil,
        maxWorkingDimension: Int? = nil,
        mode: FocusStackMode = .detailed
    ) {
        self.groupID = groupID
        self.assets = assets
        self.excludedAssetIDs = excludedAssetIDs
        self.referenceAssetID = referenceAssetID
        self.maxWorkingDimension = maxWorkingDimension
        self.mode = mode
    }
}

/// Output produced by `FocusStackService` after fusing a focus bracket.
public struct FocusStackResult: @unchecked Sendable {
    public let groupID: String
    public let fusedImage: CGImage
    /// Optional CoreAnimation-safe (`<= 4,096 px` longest edge) 8-bit Display P3 preview `CGImage`
    /// allowing lightweight retention after the full 16-bit master is auto-saved to `"Kestrel Masters"`.
    public let displayPreviewImage: CGImage?
    public let coverageMapImage: CGImage?
    public let referencePreviewImage: CGImage?
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let fusedSliceCount: Int
    public let elapsedSeconds: Double
    /// `true` once the heavy 16-bit `fusedImage` export buffer has been released in favor of `displayPreviewImage`.
    public let isCompactedForPreview: Bool
    /// Optional persisted PNG URL for `coverageMapImage` so Source Map diagnostics survive album switches and relaunches.
    public let coverageMapURL: URL?
    /// Optional persisted JPEG URL for `displayPreviewImage` so Focus Stack previews survive album switches and relaunches.
    public let displayPreviewURL: URL?
    /// Optional persisted JPEG URL for `referencePreviewImage` so Split comparison survives album switches and relaunches.
    public let referencePreviewURL: URL?

    /// Creates a focus-stack result container.
    public init(
        groupID: String,
        fusedImage: CGImage,
        coverageMapImage: CGImage?,
        referencePreviewImage: CGImage?,
        fusedSliceCount: Int,
        elapsedSeconds: Double,
        displayPreviewImage: CGImage? = nil,
        pixelWidth: Int? = nil,
        pixelHeight: Int? = nil,
        isCompactedForPreview: Bool = false,
        coverageMapURL: URL? = nil,
        displayPreviewURL: URL? = nil,
        referencePreviewURL: URL? = nil
    ) {
        self.groupID = groupID
        self.fusedImage = fusedImage
        self.displayPreviewImage = displayPreviewImage
        self.coverageMapImage = coverageMapImage
        self.referencePreviewImage = referencePreviewImage
        self.pixelWidth = pixelWidth ?? fusedImage.width
        self.pixelHeight = pixelHeight ?? fusedImage.height
        self.fusedSliceCount = fusedSliceCount
        self.elapsedSeconds = elapsedSeconds
        self.isCompactedForPreview = isCompactedForPreview
        self.coverageMapURL = coverageMapURL
        self.displayPreviewURL = displayPreviewURL
        self.referencePreviewURL = referencePreviewURL
    }

    /// Returns a copy carrying persisted Focus Stack preview and diagnostic artifact URLs.
    public func withPersistedArtifacts(
        coverageMapURL: URL? = nil,
        displayPreviewURL: URL? = nil,
        referencePreviewURL: URL? = nil
    ) -> FocusStackResult {
        FocusStackResult(
            groupID: groupID,
            fusedImage: fusedImage,
            coverageMapImage: coverageMapImage,
            referencePreviewImage: referencePreviewImage,
            fusedSliceCount: fusedSliceCount,
            elapsedSeconds: elapsedSeconds,
            displayPreviewImage: displayPreviewImage,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            isCompactedForPreview: isCompactedForPreview,
            coverageMapURL: coverageMapURL ?? self.coverageMapURL,
            displayPreviewURL: displayPreviewURL ?? self.displayPreviewURL,
            referencePreviewURL: referencePreviewURL ?? self.referencePreviewURL
        )
    }

    /// Releases the heavy 16-bit `fusedImage` export buffer once saved to `"Kestrel Masters"`, retaining
    /// the lightweight `displayPreviewImage` (and `coverageMapImage` / `referencePreviewImage`) for instant viewing.
    public func compactedForPreviewRetention() -> FocusStackResult {
        guard !isCompactedForPreview, let preview = displayPreviewImage else { return self }
        return FocusStackResult(
            groupID: groupID,
            fusedImage: preview,
            coverageMapImage: coverageMapImage,
            referencePreviewImage: referencePreviewImage,
            fusedSliceCount: fusedSliceCount,
            elapsedSeconds: elapsedSeconds,
            displayPreviewImage: preview,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            isCompactedForPreview: true,
            coverageMapURL: coverageMapURL,
            displayPreviewURL: displayPreviewURL,
            referencePreviewURL: referencePreviewURL
        )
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

/// Preview inspection modes after stitching a panorama sweep on the canvas.
public enum PanoramaPreviewMode: String, CaseIterable, Identifiable, Sendable {
    case result = "Result"
    case alignmentMap = "Alignment"

    public var id: String { rawValue }
}

/// Parameters for stitching a multi-frame panorama sweep on Metal.
public struct PanoramaRequest: Sendable {
    public let groupID: String
    public let assets: [PhotoAsset]
    public let projection: PanoramaProjection
    public let horizonAngleDegrees: Double
    public let autoCrop: Bool
    public let boundaryWarp: Double
    public let maxWorkingDimension: Int?

    /// Creates a panorama stitch request.
    ///
    /// Args:
    ///   groupID: Identifier of the panorama `PhotoGroup`.
    ///   assets: Ordered or unordered sweep frames.
    ///   projection: Geometric surface projection (`.auto`, `.planar`, `.cylindrical`, `.spherical`).
    ///   horizonAngleDegrees: Manual horizon tilt adjustment in degrees (`-10 ... +10`).
    ///   autoCrop: When `true`, trims irregular outer borders to the largest valid inscribed rectangle.
    ///   boundaryWarp: Content-preserving boundary warp fraction in `[0.0, 1.0]` pulling curved edges to the bounding rectangle.
    ///   maxWorkingDimension: Optional longest-edge working cap per source frame.
    public init(
        groupID: String,
        assets: [PhotoAsset],
        projection: PanoramaProjection = .auto,
        horizonAngleDegrees: Double = 0.0,
        autoCrop: Bool = true,
        boundaryWarp: Double = 0.0,
        maxWorkingDimension: Int? = nil
    ) {
        self.groupID = groupID
        self.assets = assets
        self.projection = projection
        self.horizonAngleDegrees = horizonAngleDegrees
        self.autoCrop = autoCrop
        self.boundaryWarp = min(1.0, max(0.0, boundaryWarp))
        self.maxWorkingDimension = maxWorkingDimension
    }
}

/// Chronological display and navigation ordering for `GroupGalleryGridView`.
public enum GallerySortOrder: String, CaseIterable, Identifiable, Codable, Sendable {
    /// Chronological ascending order (`Oldest → Newest`).
    case oldestFirst = "Oldest First"
    /// Reverse-chronological descending order (`Newest → Oldest`).
    case newestFirst = "Newest First"

    public var id: String { rawValue }
}

/// Metadata manifest describing a disk-backed deep-zoom tile pyramid for ultra-wide panoramas.
///
/// Level `0` stores full `1:1` native sensor tiles (`tileSize × tileSize`), while higher level
/// indices downsample by `2^level` down to a compact overview fitting comfortably in a single
/// Metal texture or CoreAnimation preview layer.
public struct PanoramaTilePyramidManifest: Codable, Sendable, Equatable {
    public let width: Int
    public let height: Int
    public let tileSize: Int
    public let levelCount: Int
    public let colorSpaceName: String
    public let fileExtension: String

    /// Creates a panorama deep-zoom tile pyramid manifest.
    ///
    /// Args:
    ///   width: Native full-resolution level-0 pixel width.
    ///   height: Native full-resolution level-0 pixel height.
    ///   tileSize: Square tile edge size in pixels (typically `1024`).
    ///   levelCount: Total mip level count (`>= 1`, where `0` is full `1:1` native resolution).
    ///   colorSpaceName: Encoded tile color space identifier (`"displayP3"`).
    ///   fileExtension: Tile file extension without leading dot (`"jpg"`).
    public init(
        width: Int,
        height: Int,
        tileSize: Int = 1_024,
        levelCount: Int,
        colorSpaceName: String = "displayP3",
        fileExtension: String = "jpg"
    ) {
        self.width = max(1, width)
        self.height = max(1, height)
        self.tileSize = max(128, tileSize)
        self.levelCount = max(1, levelCount)
        self.colorSpaceName = colorSpaceName
        self.fileExtension = fileExtension
    }

    /// Returns pixel dimensions and `(cols, rows)` tile grid counts for mip `level`.
    ///
    /// Args:
    ///   level: Zero-based mip level clamped to `0 ..< levelCount`.
    ///
    /// Returns:
    ///   Tuple `(width, height, cols, rows)` for the requested mip level.
    public func levelDimensions(level: Int) -> (width: Int, height: Int, cols: Int, rows: Int) {
        let safeWidth = max(1, width)
        let safeHeight = max(1, height)
        let safeTileSize = max(1, tileSize)
        let maxLevel = max(0, min(levelCount - 1, 30))
        let clamped = max(0, min(maxLevel, level))
        let divisor = 1 << clamped
        let lw = max(1, Int((Double(safeWidth) / Double(divisor)).rounded(.up)))
        let lh = max(1, Int((Double(safeHeight) / Double(divisor)).rounded(.up)))
        let cols = max(1, (lw + safeTileSize - 1) / safeTileSize)
        let rows = max(1, (lh + safeTileSize - 1) / safeTileSize)
        return (lw, lh, cols, rows)
    }

    /// Returns the tile file URL for `(level, col, row)` under `directory`.
    ///
    /// Args:
    ///   directory: Root tile pyramid directory containing `manifest.json` and `tiles/`.
    ///   level: Zero-based mip level index.
    ///   col: Zero-based column tile index.
    ///   row: Zero-based row tile index.
    ///
    /// Returns:
    ///   File URL `<directory>/tiles/L<level>/<col>_<row>.<fileExtension>`.
    public func tileFileURL(in directory: URL, level: Int, col: Int, row: Int) -> URL {
        directory
            .appendingPathComponent("tiles", isDirectory: true)
            .appendingPathComponent("L\(level)", isDirectory: true)
            .appendingPathComponent("\(col)_\(row).\(fileExtension)", isDirectory: false)
    }

    /// Loads `manifest.json` from a tile pyramid directory, returning `nil` if absent or unreadable.
    public static func load(from directory: URL) -> PanoramaTilePyramidManifest? {
        let url = directory.appendingPathComponent("manifest.json", isDirectory: false)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(PanoramaTilePyramidManifest.self, from: data)
    }
}

/// Persisted diagnostic and deep-zoom artifact record linking a computed Focus Stack or Panorama
/// master to both its originating `PhotoGroup` and its exported Apple Photos / disk master asset.
public struct MergedMasterRecord: Identifiable, Codable, Sendable, Equatable {
    public var id: String { masterID }
    public let masterID: String
    public let sourceGroupID: String
    public let sourceAssetIDs: [String]
    public let exportedAssetID: String?
    public let kind: GroupKind
    public let projection: PanoramaProjection?
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let matchedFeatureCount: Int
    public let fusedSliceCount: Int
    public let elapsedSeconds: Double
    public let alignmentMapPath: String?
    public let coverageMapPath: String?
    public let displayPreviewPath: String?
    public let tilePyramidDir: String?
    public let createdAt: Date

    /// Creates a persisted merged-master record.
    public init(
        masterID: String,
        sourceGroupID: String,
        sourceAssetIDs: [String],
        exportedAssetID: String? = nil,
        kind: GroupKind,
        projection: PanoramaProjection? = nil,
        pixelWidth: Int,
        pixelHeight: Int,
        matchedFeatureCount: Int = 0,
        fusedSliceCount: Int = 0,
        elapsedSeconds: Double = 0.0,
        alignmentMapPath: String? = nil,
        coverageMapPath: String? = nil,
        displayPreviewPath: String? = nil,
        tilePyramidDir: String? = nil,
        createdAt: Date = Date()
    ) {
        self.masterID = masterID
        self.sourceGroupID = sourceGroupID
        self.sourceAssetIDs = sourceAssetIDs
        self.exportedAssetID = exportedAssetID
        self.kind = kind
        self.projection = projection
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.matchedFeatureCount = matchedFeatureCount
        self.fusedSliceCount = fusedSliceCount
        self.elapsedSeconds = elapsedSeconds
        self.alignmentMapPath = alignmentMapPath
        self.coverageMapPath = coverageMapPath
        self.displayPreviewPath = displayPreviewPath
        self.tilePyramidDir = tilePyramidDir
        self.createdAt = createdAt
    }

    /// Returns a copy with `exportedAssetID` linked after auto-save or manual export finishes.
    public func withExportedAssetID(_ identifier: String) -> MergedMasterRecord {
        MergedMasterRecord(
            masterID: masterID,
            sourceGroupID: sourceGroupID,
            sourceAssetIDs: sourceAssetIDs,
            exportedAssetID: identifier,
            kind: kind,
            projection: projection,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            matchedFeatureCount: matchedFeatureCount,
            fusedSliceCount: fusedSliceCount,
            elapsedSeconds: elapsedSeconds,
            alignmentMapPath: alignmentMapPath,
            coverageMapPath: coverageMapPath,
            displayPreviewPath: displayPreviewPath,
            tilePyramidDir: tilePyramidDir,
            createdAt: createdAt
        )
    }
}

/// Output produced by `PanoramaService` after stitching a panorama sweep.
public struct PanoramaResult: @unchecked Sendable {
    public let groupID: String
    /// Full-resolution 16-bit Display P3 stitched master `CGImage` used for saving and exporting.
    public let stitchedImage: CGImage
    /// CoreAnimation- and GPU-safe (`<= 8,192 px` longest edge) 8-bit Display P3 preview `CGImage`
    /// so `SwiftUI.Image` / `WindowServer` never renders ultra-wide panoramas as black quads.
    public let displayPreviewImage: CGImage?
    public let alignmentMapImage: CGImage?
    public let matchedFeatureCount: Int
    public let resolvedProjection: PanoramaProjection
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let elapsedSeconds: Double
    /// `true` once the heavy 16-bit `stitchedImage` export buffer has been released in favor of `displayPreviewImage`.
    public let isCompactedForPreview: Bool
    /// Optional disk-backed deep-zoom tile pyramid directory containing `manifest.json` and `tiles/L<k>/`.
    public let tilePyramidURL: URL?
    /// Optional persisted PNG URL for `alignmentMapImage` so diagnostics survive album switches and relaunches.
    public let alignmentMapURL: URL?

    /// Creates a stitched panorama result.
    ///
    /// Args:
    ///   groupID: Owning `PhotoGroup.id`.
    ///   stitchedImage: Final 16-bit Display P3 stitched panorama `CGImage`.
    ///   resolvedProjection: Concrete projection chosen when `request.projection == .auto`.
    ///   pixelWidth: Output panorama pixel width.
    ///   pixelHeight: Output panorama pixel height.
    ///   elapsedSeconds: End-to-end stitch wall duration in seconds.
    ///   alignmentMapImage: Optional diagnostic overlay showing warped frame footprints, Graph-Cut seams, and matched RANSAC inlier features.
    ///   matchedFeatureCount: Total number of inlier feature correspondences used across frame overlaps.
    ///   displayPreviewImage: Optional `<= 8,192 px` CoreAnimation-safe canvas preview.
    ///   isCompactedForPreview: Whether the heavy 16-bit export buffer has been compacted after auto-save.
    ///   tilePyramidURL: Optional disk directory holding the full-resolution `1024 px` tile pyramid.
    ///   alignmentMapURL: Optional persisted file URL for the diagnostic alignment map image.
    public init(
        groupID: String,
        stitchedImage: CGImage,
        resolvedProjection: PanoramaProjection,
        pixelWidth: Int,
        pixelHeight: Int,
        elapsedSeconds: Double,
        alignmentMapImage: CGImage? = nil,
        matchedFeatureCount: Int = 0,
        displayPreviewImage: CGImage? = nil,
        isCompactedForPreview: Bool = false,
        tilePyramidURL: URL? = nil,
        alignmentMapURL: URL? = nil
    ) {
        self.groupID = groupID
        self.stitchedImage = stitchedImage
        self.displayPreviewImage = displayPreviewImage
        self.alignmentMapImage = alignmentMapImage
        self.matchedFeatureCount = matchedFeatureCount
        self.resolvedProjection = resolvedProjection
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.elapsedSeconds = elapsedSeconds
        self.isCompactedForPreview = isCompactedForPreview
        self.tilePyramidURL = tilePyramidURL
        self.alignmentMapURL = alignmentMapURL
    }

    /// Returns a copy carrying persisted tile-pyramid and alignment-map URLs.
    public func withPersistedArtifacts(
        tilePyramidURL: URL? = nil,
        alignmentMapURL: URL? = nil
    ) -> PanoramaResult {
        PanoramaResult(
            groupID: groupID,
            stitchedImage: stitchedImage,
            resolvedProjection: resolvedProjection,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            elapsedSeconds: elapsedSeconds,
            alignmentMapImage: alignmentMapImage,
            matchedFeatureCount: matchedFeatureCount,
            displayPreviewImage: displayPreviewImage,
            isCompactedForPreview: isCompactedForPreview,
            tilePyramidURL: tilePyramidURL ?? self.tilePyramidURL,
            alignmentMapURL: alignmentMapURL ?? self.alignmentMapURL
        )
    }

    /// Releases the heavy 16-bit `stitchedImage` export buffer once saved to `"Kestrel Masters"`, retaining
    /// the lightweight `<= 8,192 px` `displayPreviewImage`, `alignmentMapImage`, and persisted artifact URLs
    /// for instant Loupe viewing.
    public func compactedForPreviewRetention() -> PanoramaResult {
        guard !isCompactedForPreview, let preview = displayPreviewImage else { return self }
        return PanoramaResult(
            groupID: groupID,
            stitchedImage: preview,
            resolvedProjection: resolvedProjection,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            elapsedSeconds: elapsedSeconds,
            alignmentMapImage: alignmentMapImage,
            matchedFeatureCount: matchedFeatureCount,
            displayPreviewImage: preview,
            isCompactedForPreview: true,
            tilePyramidURL: tilePyramidURL,
            alignmentMapURL: alignmentMapURL
        )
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
    public let subjectBoundingBox: NormalizedBoundingBox?

    /// Creates a species prediction result.
    public init(
        primary: SpeciesCandidate,
        alternatives: [SpeciesCandidate] = [],
        hasOverconfidenceWarning: Bool = true,
        isOutOfRangeOrCaptiveWarning: Bool = false,
        diagnosticNote: String? = nil,
        isOnlineVerified: Bool = false,
        subjectBoundingBox: NormalizedBoundingBox? = nil
    ) {
        self.primary = primary
        self.alternatives = alternatives
        self.hasOverconfidenceWarning = hasOverconfidenceWarning
        self.isOutOfRangeOrCaptiveWarning = isOutOfRangeOrCaptiveWarning
        self.diagnosticNote = diagnosticNote
        self.isOnlineVerified = isOnlineVerified
        self.subjectBoundingBox = subjectBoundingBox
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

/// Shared distribution constants for Kestrel's GitHub-hosted offline BioCLIP 2.5 model pack.
public enum KestrelReleaseDefaults {
    /// Default GitHub Releases tag hosting the compiled 4-part BioCLIP 2.5 Neural Engine pack.
    public static let defaultModelPackReleaseTag = "models-bioclip25-v1"
    /// Default HTTPS manifest URL for 1-click in-app model pack download.
    public static let defaultModelPackManifestURL = URL(
        string: "https://github.com/nekrutnikolai/kestrel/releases/download/models-bioclip25-v1/manifest.json"
    )!
    /// User-facing approximate download size shown in Settings and first-run prompts.
    public static let defaultModelPackSizeLabel = "1.3 GB"
    /// Recommended minimum free disk space before downloading & unpacking the model pack (`3 GiB`).
    public static let minimumRecommendedFreeDiskBytesForModelPack: Int64 = 3 * 1_073_741_824
    /// GitHub Issue chooser URL opened by Help → Report a Bug….
    public static let githubIssuesNewURL = URL(
        string: "https://github.com/nekrutnikolai/kestrel/issues/new?template=bug_report.yml"
    )!

    /// Returns the canonical per-user directory for downloaded BioCLIP 2.5 model packs
    /// (`~/Library/Application Support/Kestrel/Models`).
    public static func defaultModelsRootURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                .appendingPathComponent("Library", isDirectory: true)
                .appendingPathComponent("Application Support", isDirectory: true)
        return base
            .appendingPathComponent("Kestrel", isDirectory: true)
            .appendingPathComponent("Models", isDirectory: true)
    }

    /// Resolves symlinks on the deepest existing ancestor of `url` and re-appends any
    /// non-existent trailing path components (avoiding macOS `resolvingSymlinksInPath()`
    /// leaving non-existent children unresolved under symlinked parent directories).
    public static func resolvingDeepestExistingAncestor(for url: URL) -> URL {
        let standardized = url.standardizedFileURL
        let fm = FileManager.default
        var current = standardized
        var missingTail: [String] = []
        while !fm.fileExists(atPath: current.path) {
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            missingTail.append(current.lastPathComponent)
            current = parent
        }
        var resolved = current.resolvingSymlinksInPath().standardizedFileURL
        for component in missingTail.reversed() {
            resolved.appendPathComponent(component)
        }
        return resolved.standardizedFileURL
    }

    /// Returns `true` when `path` is absolute, not itself a symbolic link, and resolves strictly
    /// inside `modelsRoot` (defaulting to `defaultModelsRootURL()`).
    public static func isManagedModelPath(_ path: String, inside modelsRoot: URL = defaultModelsRootURL()) -> Bool {
        guard !path.isEmpty, path.hasPrefix("/") else { return false }
        let candidate = URL(fileURLWithPath: path).standardizedFileURL
        if let vals = try? candidate.resourceValues(forKeys: [.isSymbolicLinkKey]),
           vals.isSymbolicLink == true {
            return false
        }
        let canonicalRoot = resolvingDeepestExistingAncestor(for: modelsRoot).path
        let requiredPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"
        let canonicalCandidate = resolvingDeepestExistingAncestor(for: candidate).path
        guard canonicalCandidate.hasPrefix(requiredPrefix) else { return false }
        return canonicalCandidate.count > requiredPrefix.count
    }

    /// Returns `true` when `path` points inside a read-only bundled `.app/Contents/Resources/ModelPack`
    /// directory or the system-wide `/Library/Application Support/Kestrel/Models` location
    /// (including APFS firmlinked `/System/Volumes/Data/Library/...` paths).
    public static func isEmbeddedOrSystemModelPath(_ path: String) -> Bool {
        guard !path.isEmpty else { return false }
        let normalized = path.hasPrefix("/")
            ? resolvingDeepestExistingAncestor(for: URL(fileURLWithPath: path)).path
            : path
        return normalized.contains(".app/Contents/Resources/ModelPack")
            || normalized.hasPrefix("/Library/Application Support/Kestrel/Models")
            || normalized.hasPrefix("/System/Volumes/Data/Library/Application Support/Kestrel/Models")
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
    /// Newly created Apple Photos `PHAsset.localIdentifier`s or local file paths for exported merged masters.
    public let createdMasterIdentifiers: [String]

    /// Creates an export summary result.
    public init(
        exportedAssetCount: Int,
        exportedMasterCount: Int,
        syncedFavoriteCount: Int = 0,
        destinationSummary: String,
        createdMasterIdentifiers: [String] = []
    ) {
        self.exportedAssetCount = exportedAssetCount
        self.exportedMasterCount = exportedMasterCount
        self.syncedFavoriteCount = syncedFavoriteCount
        self.destinationSummary = destinationSummary
        self.createdMasterIdentifiers = createdMasterIdentifiers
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
    func updatePreheatWindow(focused: [PhotoAsset], targetPixelSize: Int)
    /// Batch-warms `PHAsset` lookups in a single PhotoKit query for upcoming scrolled gallery rows.
    func prefetchGalleryAssets(_ assets: [PhotoAsset])
    /// Fast header-only optical EXIF reader (`cameraMake`, `cameraModel`, `lensModel`, `focalLengthMM`, exposure)
    /// that never downloads full iCloud RAWs or renders adjustments, powering whole-library `Insights` & search.
    func loadOpticalMetadata(for asset: PhotoAsset) async -> EXIFMetadata?
    /// Releases transient source proxy/preheat/ring-buffer caches when switching to another photo source.
    func clearSourceCaches()
    /// Trims transient PhotoKit preheat, proxy, and temporary RAW clone caches under Unified Memory pressure.
    func trimTransientCaches(keepFocusedOnly: Bool)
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

    /// Default no-op preheat hook for non-PhotoKit or mock sources.
    func updatePreheatWindow(focused: [PhotoAsset], targetPixelSize: Int) {
        _ = (focused, targetPixelSize)
    }

    /// Default no-op gallery batch `PHAsset` pre-warm hook.
    func prefetchGalleryAssets(_ assets: [PhotoAsset]) {
        _ = assets
    }

    /// Default optical metadata fallback returning `asset.metadata` when already populated.
    func loadOpticalMetadata(for asset: PhotoAsset) async -> EXIFMetadata? {
        asset.metadata
    }

    /// Default no-op source cache release hook.
    func clearSourceCaches() {}

    /// Default transient cache trim hook delegating to `clearSourceCaches()` on full purge.
    func trimTransientCaches(keepFocusedOnly: Bool) {
        if !keepFocusedOnly {
            clearSourceCaches()
        }
    }
}

/// Abstracts Tier 1 preview upload, Tier 1.5 sub-8 ms scrub textures, and Tier 2 16-bit GPU RAW demosaicing.
public protocol ImageRenderService: Sendable {
    func isHardwareAccelerated() -> Bool
    /// Synchronous `< 20 µs` GPU cache lookup returning the highest cached frame `>= minimumTier`, or `nil` on miss.
    func cachedFrame(for asset: PhotoAsset, minimumTier: FrameQualityTier) -> RenderedFrame?
    func uploadPreview(_ cgImage: CGImage) async throws -> RenderedFrame
    /// Fast `< 8 ms` Tier 1.5 embedded-JPEG / preheated-PhotoKit scrub preview frame (`1600–2048 px`).
    func decodeScrubPreviewFrame(for asset: PhotoAsset, maxPixelSize: Int) async throws -> RenderedFrame
    func decodeFrame(
        for asset: PhotoAsset,
        fullSensor: Bool,
        onDownloadProgress: (@Sendable (Double) -> Void)?
    ) async throws -> (frame: RenderedFrame, updatedMetadata: EXIFMetadata?, resolvedFilename: String?)
    /// Asynchronously pre-populates `TextureCache` for directional `±N` neighbor assets around `center`.
    func prefetchNeighbors(
        center: PhotoAsset,
        orderedNeighbors: [PhotoAsset],
        scrubPixelSize: Int,
        promoteAdjacentTo4K: Bool
    )
    /// Cancels background `.utility` neighbor `#4k` prefetches so an interactive foreground decode or zoom
    /// acquires the GPU demosaic gate without head-of-line FIFO waiting.
    func prioritizeInteractiveDecode(for assetID: String)
    func clearCaches()
    /// Trims GPU `TextureCache` down to `targetBytes` and clears Core Image intermediate render caches.
    func trimCaches(targetBytes: Int)
    /// Returns live Apple Silicon GPU and `TextureCache` occupancy metrics for `Kestrel Help` diagnostics.
    func renderDiagnostics() -> KestrelRenderDiagnostics
    /// Builds a disk-backed deep-zoom `PanoramaTilePyramidManifest` for an existing ultra-wide asset
    /// (e.g., panoramas exported before tile pyramids were introduced), returning `nil` if unsupported.
    func buildTilePyramid(for asset: PhotoAsset, into directory: URL) async throws -> PanoramaTilePyramidManifest?
}

public extension ImageRenderService {
    func buildTilePyramid(for asset: PhotoAsset, into directory: URL) async throws -> PanoramaTilePyramidManifest? {
        _ = (asset, directory)
        return nil
    }
    func renderDiagnostics() -> KestrelRenderDiagnostics {
        let accel = isHardwareAccelerated()
        return KestrelRenderDiagnostics(
            gpuDeviceName: accel ? "Apple Silicon Metal GPU" : "CoreGraphics CPU Fallback",
            isHardwareAccelerated: accel,
            textureCacheBytes: 0,
            textureCacheMaxBytes: 384 * 1024 * 1024,
            textureCacheEntryCount: 0
        )
    }
    func prioritizeInteractiveDecode(for assetID: String) {
        _ = assetID
    }
    func trimCaches(targetBytes: Int) {
        if targetBytes <= 0 {
            clearCaches()
        }
    }
    func cachedFrame(for asset: PhotoAsset, minimumTier: FrameQualityTier) -> RenderedFrame? {
        _ = (asset, minimumTier)
        return nil
    }

    func decodeScrubPreviewFrame(for asset: PhotoAsset, maxPixelSize: Int) async throws -> RenderedFrame {
        _ = maxPixelSize
        let decoded = try await decodeFrame(for: asset, fullSensor: false, onDownloadProgress: nil)
        return decoded.frame
    }

    func prefetchNeighbors(
        center: PhotoAsset,
        orderedNeighbors: [PhotoAsset],
        scrubPixelSize: Int,
        promoteAdjacentTo4K: Bool
    ) {
        _ = (center, orderedNeighbors, scrubPixelSize, promoteAdjacentTo4K)
    }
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
    /// Fast (`~2 ms` on ANE) coarse Apple Vision biological & scene tagger powering instant `"bird"`, `"plant"`,
    /// `"flower"`, `"dog"`, `"mountain"` search even before full 4-crop BioCLIP species ID runs.
    func extractCoarseSceneTags(from preview: CGImage) async -> [String]
    /// Fast (`~8–12 ms` on ANE) foreground/saliency subject bounding-box detector returning top-left normalized `[0, 1]`
    /// coordinates for Loupe animal highlighting when an older catalog record lacks a cached `subjectBoundingBox`.
    func detectPrimarySubjectBox(in preview: CGImage) async -> NormalizedBoundingBox?
    /// Unloads idle heavy ML weights (e.g., 36k-taxon embedding matrix and 4-part CoreML models) under memory pressure.
    func purgeIdleRuntime() async
    /// Removes a user-managed downloaded model pack (or unlinks an external local pack without deleting user files)
    /// and returns the refreshed `ModelPackStatus`.
    func removeInstalledModelPack() async throws -> ModelPackStatus
    /// Clears any interrupted `.download-cache-*` staging files left by a cancelled or failed model download.
    func clearPendingDownloadCache() async
    /// Returns `true` when interrupted `.download-cache-*` staging data exists on disk.
    func hasPendingDownloadCache() async -> Bool
}

public extension SpeciesIDService {
    func purgeIdleRuntime() async {}
    func removeInstalledModelPack() async throws -> ModelPackStatus {
        await modelPackStatus()
    }
    func clearPendingDownloadCache() async {}
    func hasPendingDownloadCache() async -> Bool { false }
    func extractCoarseSceneTags(from preview: CGImage) async -> [String] {
        _ = preview
        return []
    }

    func detectPrimarySubjectBox(in preview: CGImage) async -> NormalizedBoundingBox? {
        _ = preview
        return nil
    }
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
