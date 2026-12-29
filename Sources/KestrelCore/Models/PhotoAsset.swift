import Foundation

/// Where an asset originates: either a local filesystem URL (SD card / folder staging)
/// or an Apple Photos library item accessed via PhotoKit.
public enum AssetOrigin: Hashable, Codable, Sendable {
    case localFile(URL)
    case photoLibrary(localIdentifier: String)
}

/// Non-destructive culling state persisted in Kestrel's local SQLite sidecar catalog.
public enum PickState: String, Codable, CaseIterable, Sendable {
    case undecided
    case picked
    case rejected
}

/// Core EXIF / optics / geolocation metadata extracted cheaply via ImageIO (Tier 1)
/// or PhotoKit asset properties without demosaicing the RAW.
public struct EXIFMetadata: Hashable, Codable, Sendable {
    public var captureDate: Date?
    public var cameraMake: String?
    public var cameraModel: String?
    public var lensModel: String?
    public var focalLengthMM: Double?
    public var apertureFNumber: Double?
    public var shutterSpeedSeconds: Double?
    public var iso: Int?
    public var pixelWidth: Int?
    public var pixelHeight: Int?
    public var latitude: Double?
    public var longitude: Double?
    public var isRAW: Bool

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
        isRAW: Bool = false
    ) {
        self.captureDate = captureDate
        self.cameraMake = cameraMake
        self.cameraModel = cameraModel
        self.lensModel = lensModel
        self.focalLengthMM = focalLengthMM
        self.apertureFNumber = apertureFNumber
        self.shutterSpeedSeconds = shutterSpeedSeconds
        self.iso = iso
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.latitude = latitude
        self.longitude = longitude
        self.isRAW = isRAW
    }

    public var formattedShutter: String? {
        guard let s = shutterSpeedSeconds, s > 0 else { return nil }
        if s >= 1.0 {
            return String(format: "%.1fs", s)
        }
        let denom = Int((1.0 / s).rounded())
        return "1/\(max(denom, 1))s"
    }

    public var formattedAperture: String? {
        guard let f = apertureFNumber, f > 0 else { return nil }
        return String(format: "f/%.1f", f)
    }

    public var formattedFocalLength: String? {
        guard let mm = focalLengthMM, mm > 0 else { return nil }
        return "\(Int(mm.rounded())) mm"
    }

    public var formattedDimensions: String? {
        guard let w = pixelWidth, let h = pixelHeight, w > 0, h > 0 else { return nil }
        let mp = Double(w * h) / 1_000_000.0
        return String(format: "%d × %d (%.1f MP)", w, h, mp)
    }
}

/// A single photo asset tracked non-destructively by Kestrel.
public struct PhotoAsset: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let filename: String
    public let origin: AssetOrigin
    public var metadata: EXIFMetadata
    public var pickState: PickState
    public var sharpnessScore: Double?
    public var speciesLabel: String?

    public init(
        id: String,
        filename: String,
        origin: AssetOrigin,
        metadata: EXIFMetadata = EXIFMetadata(),
        pickState: PickState = .undecided,
        sharpnessScore: Double? = nil,
        speciesLabel: String? = nil
    ) {
        self.id = id
        self.filename = filename
        self.origin = origin
        self.metadata = metadata
        self.pickState = pickState
        self.sharpnessScore = sharpnessScore
        self.speciesLabel = speciesLabel
    }

    public var fileURL: URL? {
        if case let .localFile(url) = origin { return url }
        return nil
    }

    public var photoLibraryIdentifier: String? {
        if case let .photoLibrary(identifier) = origin { return identifier }
        return nil
    }
}
