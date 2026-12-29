import Foundation

/// High-level photography intent detected automatically by Kestrel's grouper
/// (and manually overridable by the user).
public enum GroupKind: String, Codable, CaseIterable, Sendable {
    case burst
    case focusBracket
    case panorama
    case single

    public var displayName: String {
        switch self {
        case .burst: return "Burst"
        case .focusBracket: return "Focus Stack"
        case .panorama: return "Panorama"
        case .single: return "Single"
        }
    }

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
    public var recommendedAssetID: String?
    public var startDate: Date?
    public var endDate: Date?
    public var customTitle: String?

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
        self.recommendedAssetID = recommendedAssetID ?? assetIDs.first
        self.startDate = startDate
        self.endDate = endDate
        self.customTitle = customTitle
    }

    public var count: Int { assetIDs.count }
}
