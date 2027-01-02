import CoreGraphics
import Foundation

/// Top-left normalized `[0, 1] × [0, 1]` bounding rectangle for a detected wildlife subject on a photo.
///
/// Coordinates are normalized relative to the oriented full-frame image (`(0, 0)` = top-left,
/// `(1, 1)` = bottom-right) so subject callout boxes map accurately onto any Loupe zoom/pan state
/// without tying persistence to a specific preview pixel dimension.
public struct NormalizedBoundingBox: Hashable, Codable, Sendable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    /// Creates a normalized subject bounding box clamped safely within `[0, 1] × [0, 1]`.
    ///
    /// Args:
    ///   x: Left origin in `[0, 1]`.
    ///   y: Top origin in `[0, 1]`.
    ///   width: Normalized box width in `(0, 1]`.
    ///   height: Normalized box height in `(0, 1]`.
    public init(x: Double, y: Double, width: Double, height: Double) {
        let clampedX = min(0.98, max(0.0, x.isFinite ? x : 0.0))
        let clampedY = min(0.98, max(0.0, y.isFinite ? y : 0.0))
        let maxW = max(0.02, 1.0 - clampedX)
        let maxH = max(0.02, 1.0 - clampedY)
        self.x = clampedX
        self.y = clampedY
        self.width = min(maxW, max(0.02, width.isFinite ? width : 0.5))
        self.height = min(maxH, max(0.02, height.isFinite ? height : 0.5))
    }

    /// Creates a normalized bounding box from a top-left normalized `CGRect`.
    ///
    /// Args:
    ///   rect: Top-left normalized `CGRect` in `[0, 1] × [0, 1]`.
    public init(_ rect: CGRect) {
        self.init(
            x: Double(rect.origin.x),
            y: Double(rect.origin.y),
            width: Double(rect.size.width),
            height: Double(rect.size.height)
        )
    }

    /// Converts back to a top-left normalized `CGRect`.
    public var cgRect: CGRect {
        CGRect(x: x, y: y, width: width, height: height)
    }
}

/// Identifies where a tracked photo asset originates.
public enum AssetOrigin: Hashable, Codable, Sendable {
    /// Local filesystem file (e.g., SD card staging or local shoot folder).
    case localFile(URL)
    /// Apple Photos Library asset referenced by `PHAsset.localIdentifier`.
    case photoLibrary(localIdentifier: String)
}

/// Non-destructive culling state persisted in Kestrel's local SQLite sidecar catalog.
public enum PickState: String, Codable, CaseIterable, Sendable {
    case undecided
    case picked
    case rejected
}

/// Category of user-reported classification feedback logged in `SidecarCatalog`.
public enum ClassificationFeedbackKind: String, Codable, CaseIterable, Sendable {
    /// Feedback correcting an auto-classified group type (e.g., false `.panorama` -> `.burst`).
    case groupKind = "group_kind"
    /// Feedback correcting or clearing a wildlife species/family prediction.
    case wildlifeSpecies = "wildlife_species"
}

/// Structured user feedback record persisted locally in `SidecarCatalog` when flagging
/// a misclassified group (Panorama / Focus Stack / Burst) or misidentified wildlife species.
public struct ClassificationFeedbackRecord: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let createdAt: Date
    public let kind: ClassificationFeedbackKind
    public let assetIDs: [String]
    public let predictedValue: String
    public let correctedValue: String
    public let focalLengthMM: Double?
    public let frameCount: Int
    public let note: String?

    /// Creates a structured classification feedback record.
    ///
    /// Args:
    ///   id: Unique feedback identifier (defaults to `UUID().uuidString`).
    ///   createdAt: Timestamp when the user submitted the correction.
    ///   kind: Whether this correction applies to `.groupKind` or `.wildlifeSpecies`.
    ///   assetIDs: Member `PhotoAsset.id` values affected by the correction.
    ///   predictedValue: Original auto-detected label or group kind.
    ///   correctedValue: User-assigned corrected label or group kind.
    ///   focalLengthMM: Optional representative EXIF focal length in millimeters.
    ///   frameCount: Number of frames in the affected photo/group.
    ///   note: Optional diagnostic or user note.
    public init(
        id: String = UUID().uuidString,
        createdAt: Date = Date(),
        kind: ClassificationFeedbackKind,
        assetIDs: [String],
        predictedValue: String,
        correctedValue: String,
        focalLengthMM: Double? = nil,
        frameCount: Int = 1,
        note: String? = nil
    ) {
        self.id = id
        self.createdAt = createdAt
        self.kind = kind
        self.assetIDs = assetIDs
        self.predictedValue = predictedValue
        self.correctedValue = correctedValue
        self.focalLengthMM = focalLengthMM
        self.frameCount = max(1, frameCount)
        self.note = note
    }
}

/// Compact persisted optical & exposure EXIF fields cached in `SidecarCatalog` for Apple Photos assets.
///
/// Allows `Insights` (`Focal Length Reach`, `Camera & Lens`) and `⌘F` optical search (`"400mm"`, `"Canon"`, `"X-T5"`)
/// to aggregate across the entire photo library in `< 5 ms` on warm launches without repeating PhotoKit header reads.
public struct PersistedOpticalEXIF: Hashable, Codable, Sendable {
    public var cameraMake: String?
    public var cameraModel: String?
    public var lensModel: String?
    public var focalLengthMM: Double?
    public var focalLength35mmEquivalent: Double?
    public var apertureFNumber: Double?
    public var shutterSpeedSeconds: Double?
    public var iso: Int?

    /// Creates a persisted optical EXIF record from raw fields.
    public init(
        cameraMake: String? = nil,
        cameraModel: String? = nil,
        lensModel: String? = nil,
        focalLengthMM: Double? = nil,
        apertureFNumber: Double? = nil,
        shutterSpeedSeconds: Double? = nil,
        iso: Int? = nil,
        focalLength35mmEquivalent: Double? = nil
    ) {
        self.cameraMake = cameraMake
        self.cameraModel = cameraModel
        self.lensModel = lensModel
        self.focalLengthMM = focalLengthMM
        self.focalLength35mmEquivalent = focalLength35mmEquivalent
        self.apertureFNumber = apertureFNumber
        self.shutterSpeedSeconds = shutterSpeedSeconds
        self.iso = iso
    }

    /// Extracts optical fields from a full `EXIFMetadata` value.
    public init(from metadata: EXIFMetadata) {
        self.cameraMake = metadata.cameraMake
        self.cameraModel = metadata.cameraModel
        self.lensModel = metadata.lensModel
        self.focalLengthMM = metadata.focalLengthMM
        self.focalLength35mmEquivalent = metadata.focalLength35mmEquivalent
        self.apertureFNumber = metadata.apertureFNumber
        self.shutterSpeedSeconds = metadata.shutterSpeedSeconds
        self.iso = metadata.iso
    }

    /// Whether at least one optical or exposure field is populated.
    public var hasAnyOpticalField: Bool {
        cameraMake != nil
            || cameraModel != nil
            || lensModel != nil
            || focalLengthMM != nil
            || focalLength35mmEquivalent != nil
            || apertureFNumber != nil
            || shutterSpeedSeconds != nil
            || iso != nil
    }

    /// Merges non-nil persisted optical fields onto `metadata`.
    public func merged(into metadata: EXIFMetadata) -> EXIFMetadata {
        var copy = metadata
        if let cameraMake, !cameraMake.isEmpty { copy.cameraMake = cameraMake }
        if let cameraModel, !cameraModel.isEmpty { copy.cameraModel = cameraModel }
        if let lensModel, !lensModel.isEmpty { copy.lensModel = lensModel }
        if let focalLengthMM, focalLengthMM > 0 { copy.focalLengthMM = focalLengthMM }
        if let focalLength35mmEquivalent, focalLength35mmEquivalent > 0 {
            copy.focalLength35mmEquivalent = focalLength35mmEquivalent
        }
        if let apertureFNumber, apertureFNumber > 0 { copy.apertureFNumber = apertureFNumber }
        if let shutterSpeedSeconds, shutterSpeedSeconds > 0 { copy.shutterSpeedSeconds = shutterSpeedSeconds }
        if let iso, iso > 0 { copy.iso = iso }
        return copy
    }
}

/// Core EXIF, optics, and geolocation metadata extracted without full RAW demosaicing.
public struct EXIFMetadata: Hashable, Codable, Sendable {
    public var captureDate: Date?
    public var cameraMake: String?
    public var cameraModel: String?
    public var lensModel: String?
    public var focalLengthMM: Double?
    public var focalLength35mmEquivalent: Double?
    public var apertureFNumber: Double?
    public var shutterSpeedSeconds: Double?
    public var iso: Int?
    public var pixelWidth: Int?
    public var pixelHeight: Int?
    public var latitude: Double?
    public var longitude: Double?
    public var gpsTimestamp: Date?
    public var isRAW: Bool

    /// Creates an EXIF metadata value container.
    ///
    /// Args:
    ///   captureDate: Original capture timestamp including subsecond precision when available.
    ///   cameraMake: Camera manufacturer name (e.g., `"SONY"`, `"Canon"`).
    ///   cameraModel: Camera body model string.
    ///   lensModel: Attached lens description string.
    ///   focalLengthMM: Actual focal length in millimeters.
    ///   apertureFNumber: Aperture f-number (e.g., `5.6` for f/5.6).
    ///   shutterSpeedSeconds: Exposure duration in seconds.
    ///   iso: ISO sensitivity rating.
    ///   pixelWidth: Orientation-corrected image width in pixels.
    ///   pixelHeight: Orientation-corrected image height in pixels.
    ///   latitude: Signed WGS-84 latitude in degrees.
    ///   longitude: Signed WGS-84 longitude in degrees.
    ///   gpsTimestamp: Optional UTC timestamp recorded by the GPS receiver (used to detect stale GPS fixes).
    ///   isRAW: Whether the asset is backed by a camera RAW sensor file.
    public init(
        captureDate: Date? = nil,
        cameraMake: String? = nil,
        cameraModel: String? = nil,
        lensModel: String? = nil,
        focalLengthMM: Double? = nil,
        apertureFNumber: Double? = nil,
        shutterSpeedSeconds: Double? = nil,
        iso: Int? = nil,
        pixelWidth: Int? = nil,
        pixelHeight: Int? = nil,
        latitude: Double? = nil,
        longitude: Double? = nil,
        gpsTimestamp: Date? = nil,
        isRAW: Bool = false,
        focalLength35mmEquivalent: Double? = nil
    ) {
        self.captureDate = captureDate
        self.cameraMake = cameraMake
        self.cameraModel = cameraModel
        self.lensModel = lensModel
        self.focalLengthMM = focalLengthMM
        self.focalLength35mmEquivalent = focalLength35mmEquivalent
        self.apertureFNumber = apertureFNumber
        self.shutterSpeedSeconds = shutterSpeedSeconds
        self.iso = iso
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.latitude = latitude
        self.longitude = longitude
        self.gpsTimestamp = gpsTimestamp
        self.isRAW = isRAW
    }

    /// Full-frame 35mm-equivalent focal length in millimeters, preferring EXIF `FocalLenIn35mmFilm`
    /// and falling back to sensor crop-factor inference from `cameraMake` / `cameraModel` + `focalLengthMM`.
    public var resolved35mmFocalLengthMM: Double? {
        if let eq = focalLength35mmEquivalent, eq > 1.0 {
            return eq
        }
        guard let physical = focalLengthMM, physical > 0.5 else { return nil }
        return physical * inferredSensorCropFactor
    }

    /// Inferred 35mm horizontal/diagonal sensor crop multiplier (`1.0` full-frame, `1.5` APS-C, `1.6` Canon APS-C, `2.0` MFT, `0.79` Medium Format).
    public var inferredSensorCropFactor: Double {
        let make = (cameraMake ?? "").uppercased()
        let model = (cameraModel ?? "").uppercased()
        if make.contains("FUJI") {
            if model.contains("GFX") { return 0.79 }
            if model.contains("X-") || model.contains("X100") || model.contains("XT") || model.contains("XH") || model.contains("XS") || model.contains("XE") || model.contains("XM") {
                return 1.52
            }
        }
        if make.contains("CANON") || model.contains("EOS") {
            if model.contains("7D") || model.contains("90D") || model.contains("80D") || model.contains("70D")
                || model.contains("60D") || model.contains("R7") || model.contains("R10") || model.contains("R50")
                || model.contains("R100") || model.contains("REBEL") || model.contains("M50") || model.contains("M6") {
                return 1.60
            }
        }
        if make.contains("SONY") || model.contains("ILCE") {
            if model.contains("ILCE-6") || model.contains("A6") || model.contains("ZV-E10") || model.contains("FX30") {
                return 1.53
            }
        }
        if make.contains("NIKON") {
            if model.contains("D500") || model.contains("D7500") || model.contains("D7200") || model.contains("D7100") || model.contains("D7000")
                || model.contains("D5600") || model.contains("D5500") || model.contains("D5300") || model.contains("D5200") || model.contains("D5100") || model.contains("D5000")
                || model.contains("D3500") || model.contains("D3400") || model.contains("D3300") || model.contains("D3200") || model.contains("D3100") || model.contains("D3000") || model.contains("D300")
                || model.contains("Z50") || model.contains("ZFC") || model.contains("Z30") {
                return 1.52
            }
        }
        if make.contains("OLYMPUS") || make.contains("OM DIGITAL") || model.contains("OM-1") || model.contains("OM-5") || model.contains("E-M1") {
            return 2.0
        }
        if make.contains("PANASONIC") && (model.contains("DC-G") || model.contains("DMC-G")) {
            return 2.0
        }
        return 1.0
    }

    /// Human-readable shutter speed string (e.g., `"1/2000s"` or `"1.5s"`).
    ///
    /// Returns:
    ///   A formatted shutter duration string, or `nil` if unavailable.
    public var formattedShutter: String? {
        guard let s = shutterSpeedSeconds, s > 0 else { return nil }
        if s >= 1.0 {
            return String(format: "%.1fs", s)
        }
        let denom = Int((1.0 / s).rounded())
        return "1/\(max(denom, 1))s"
    }

    /// Human-readable aperture f-stop string (e.g., `"f/5.6"`).
    ///
    /// Returns:
    ///   A formatted f-stop string, or `nil` if unavailable.
    public var formattedAperture: String? {
        guard let f = apertureFNumber, f > 0 else { return nil }
        return String(format: "f/%.1f", f)
    }

    /// Human-readable focal length string (e.g., `"600 mm"`).
    ///
    /// Returns:
    ///   A formatted focal length string, or `nil` if unavailable.
    public var formattedFocalLength: String? {
        guard let mm = focalLengthMM, mm > 0 else { return nil }
        return "\(Int(mm.rounded())) mm"
    }

    /// Human-readable pixel dimensions and megapixel summary (e.g., `"8192 × 5464 (44.8 MP)"`).
    ///
    /// Returns:
    ///   A formatted resolution string, or `nil` if dimensions are unknown.
    public var formattedDimensions: String? {
        guard let w = pixelWidth, let h = pixelHeight, w > 0, h > 0 else { return nil }
        let mp = Double(w * h) / 1_000_000.0
        return String(format: "%d × %d (%.1f MP)", w, h, mp)
    }

    /// Indicates whether the recorded GPS fix appears stale relative to capture time (>24 hours apart).
    ///
    /// Returns:
    ///   `true` if both `captureDate` and `gpsTimestamp` exist and differ by more than 24 hours.
    public var hasLikelyStaleGPSFix: Bool {
        guard let capture = captureDate, let gpsTime = gpsTimestamp else { return false }
        return abs(capture.timeIntervalSince(gpsTime)) > 86_400
    }
}

/// A single photographic asset tracked non-destructively by Kestrel.
public struct PhotoAsset: Identifiable, Hashable, Codable, Sendable {
    /// Current schema version for coarse Apple Vision scene tagging.
    ///
    /// Increment when tag vocabulary, confidence thresholds, or taxonomy rules change so older
    /// persisted rows are treated as stale and refreshed in the background while remaining searchable.
    public static let currentSceneTagsSchemaVersion: Int = 2

    public let id: String
    public var filename: String
    public let origin: AssetOrigin
    public var metadata: EXIFMetadata
    public var pickState: PickState
    public var isFavorite: Bool
    public var sharpnessScore: Double?
    public var speciesLabel: String?
    public var speciesFamily: String?
    public var wildlifeScanCompleted: Bool
    public var sceneTags: [String]
    public var sceneTagsIndexed: Bool
    public var subjectBoundingBox: NormalizedBoundingBox?
    public var opticalMetadataIndexed: Bool
    public var groupKindOverride: GroupKind?
    public var manualGroupID: String?

    /// Creates a tracked photographic asset.
    ///
    /// Args:
    ///   id: Deterministic unique identifier for SQLite sidecar state persistence.
    ///   filename: Display filename (e.g., `"DSC04210.ARW"`).
    ///   origin: Underlying local URL or Apple Photos `localIdentifier`.
    ///   metadata: Extracted EXIF and optical properties.
    ///   pickState: User culling flag (`.undecided`, `.picked`, or `.rejected`).
    ///   isFavorite: Bi-directional favorite heart flag synced with Apple Photos or `SidecarCatalog`.
    ///   sharpnessScore: Optional computed subject sharpness metric.
    ///   speciesLabel: Optional wildlife species label.
    ///   speciesFamily: Optional taxonomic family name (e.g., `"Falconidae"`).
    ///   wildlifeScanCompleted: Whether automatic/manual wildlife detection has already evaluated this asset.
    ///   sceneTags: Optional coarse Apple Vision biological & scene tags (e.g., `["bird", "animal"]`, `["plant", "flower"]`).
    ///   sceneTagsIndexed: Optional flag indicating coarse Apple Vision scene tagging has already run (even if 0 tags matched).
    ///   subjectBoundingBox: Optional top-left normalized `[0, 1]` bounding box of the primary identified wildlife subject.
    ///   opticalMetadataIndexed: Optional flag indicating optical EXIF headers (`cameraModel`, `lensModel`, `focalLengthMM`) have been read.
    ///   groupKindOverride: Optional user-locked `GroupKind` override (e.g., `.burst` after flagging a false `.panorama`).
    ///   manualGroupID: Optional user-assigned group ID locking combined groups across refinement and restarts.
    public init(
        id: String,
        filename: String,
        origin: AssetOrigin,
        metadata: EXIFMetadata = EXIFMetadata(),
        pickState: PickState = .undecided,
        isFavorite: Bool = false,
        sharpnessScore: Double? = nil,
        speciesLabel: String? = nil,
        speciesFamily: String? = nil,
        wildlifeScanCompleted: Bool = false,
        sceneTags: [String] = [],
        sceneTagsIndexed: Bool? = nil,
        subjectBoundingBox: NormalizedBoundingBox? = nil,
        opticalMetadataIndexed: Bool? = nil,
        groupKindOverride: GroupKind? = nil,
        manualGroupID: String? = nil
    ) {
        self.id = id
        self.filename = filename
        self.origin = origin
        self.metadata = metadata
        self.pickState = pickState
        self.isFavorite = isFavorite
        self.sharpnessScore = sharpnessScore
        self.speciesLabel = speciesLabel
        self.speciesFamily = speciesFamily
        self.wildlifeScanCompleted = wildlifeScanCompleted
        self.sceneTags = sceneTags
        self.sceneTagsIndexed = sceneTagsIndexed ?? !sceneTags.isEmpty
        self.subjectBoundingBox = subjectBoundingBox
        self.groupKindOverride = groupKindOverride
        self.manualGroupID = manualGroupID
        if let opticalMetadataIndexed {
            self.opticalMetadataIndexed = opticalMetadataIndexed
        } else {
            switch origin {
            case .localFile:
                self.opticalMetadataIndexed = true
            case .photoLibrary:
                self.opticalMetadataIndexed = metadata.cameraModel != nil
                    || metadata.lensModel != nil
                    || metadata.focalLengthMM != nil
            }
        }
    }

    /// Local filesystem URL when `origin` is `.localFile`; otherwise `nil`.
    public var fileURL: URL? {
        if case let .localFile(url) = origin { return url }
        return nil
    }

    /// Apple Photos `PHAsset.localIdentifier` when `origin` is `.photoLibrary`; otherwise `nil`.
    public var photoLibraryIdentifier: String? {
        if case let .photoLibrary(identifier) = origin { return identifier }
        return nil
    }

    /// Canonical chronological comparator sorting by `captureDate` first and natural filename order second.
    ///
    /// Args:
    ///   lhs: Left-hand photo asset.
    ///   rhs: Right-hand photo asset.
    ///
    /// Returns:
    ///   `true` if `lhs` precedes `rhs` chronologically.
    public static func chronologicalOrder(_ lhs: PhotoAsset, _ rhs: PhotoAsset) -> Bool {
        switch (lhs.metadata.captureDate, rhs.metadata.captureDate) {
        case let (l?, r?) where l != r:
            return l < r
        default:
            let cmp = lhs.filename.localizedStandardCompare(rhs.filename)
            if cmp != .orderedSame {
                return cmp == .orderedAscending
            }
            return lhs.id < rhs.id
        }
    }
}
