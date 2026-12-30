import Foundation

/// High-level photography intent detected automatically by Kestrel's grouper
/// (and manually overridable by the user).
public enum GroupKind: String, Codable, CaseIterable, Sendable {
    case burst
    case focusBracket
    case panorama
    case single

    /// User-facing group category title aligned with macOS sidebar labels.
    public var displayName: String {
        switch self {
        case .burst: return "Burst"
        case .focusBracket: return "Focus Stack"
        case .panorama: return "Panorama"
        case .single: return "Single"
        }
    }

    /// SF Symbol name representing this group category in macOS HIG lists and toolbars.
    public var systemImage: String {
        switch self {
        case .burst: return "square.stack.3d.down.right"
        case .focusBracket: return "camera.metering.multispot"
        case .panorama: return "pano"
        case .single: return "photo"
        }
    }
}

/// A logical group of related photos (burst, focus bracket, panorama sweep, or standalone shot).
public struct PhotoGroup: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public var kind: GroupKind
    public var assetIDs: [String]
    /// Asset ID of the sharpest/recommended frame once burst ranking completes (`nil` while unranked).
    public var recommendedAssetID: String?
    public var startDate: Date?
    public var endDate: Date?
    public var customTitle: String?

    /// Creates a photo group.
    ///
    /// Args:
    ///   id: Stable group identifier within the current session.
    ///   kind: Detected or user-assigned group classification.
    ///   assetIDs: Ordered member `PhotoAsset.id` values.
    ///   recommendedAssetID: Optional top-ranked asset ID (`nil` when sharpness scoring has not run yet).
    ///   startDate: Earliest capture timestamp in the group.
    ///   endDate: Latest capture timestamp in the group.
    ///   customTitle: Optional user-assigned group label.
    public init(
        id: String,
        kind: GroupKind,
        assetIDs: [String],
        recommendedAssetID: String? = nil,
        startDate: Date? = nil,
        endDate: Date? = nil,
        customTitle: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.assetIDs = assetIDs
        self.recommendedAssetID = recommendedAssetID
        self.startDate = startDate
        self.endDate = endDate
        self.customTitle = customTitle
    }

    /// Number of member photos in this group.
    public var count: Int { assetIDs.count }

    /// Asset ID to focus initially when selecting this group (`recommendedAssetID` if ranked, else first frame).
    public var primaryAssetID: String? { recommendedAssetID ?? assetIDs.first }
}
