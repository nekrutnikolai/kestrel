import Foundation

/// Phase 0/1 baseline temporal + optical-metadata auto-grouper.
/// Clusters rapidly captured frames with matching focal length into burst candidates
/// (ready to be refined by Vision feature prints and registration in Phase 1).
public struct TemporalGrouper: Sendable {
    public var maxBurstGapSeconds: TimeInterval
    public var focalLengthToleranceMM: Double

    public init(maxBurstGapSeconds: TimeInterval = 2.0, focalLengthToleranceMM: Double = 2.0) {
        self.maxBurstGapSeconds = maxBurstGapSeconds
        self.focalLengthToleranceMM = focalLengthToleranceMM
    }

    /// Partitions photo assets into burst and single groups using capture cadence and optics.
    ///
    /// Args:
    ///   assets: Unordered or ordered photo assets with extracted EXIF metadata.
    ///
    /// Returns:
    ///   Chronological `PhotoGroup` values, each nominating a recommended top-sharpness frame.
    public func group(assets: [PhotoAsset]) -> [PhotoGroup] {
        guard !assets.isEmpty else { return [] }

        let sorted = assets.sorted { lhs, rhs in
            switch (lhs.metadata.captureDate, rhs.metadata.captureDate) {
            case let (l?, r?) where l != r:
                return l < r
            default:
                return lhs.filename.localizedStandardCompare(rhs.filename) == .orderedAscending
            }
        }

        var buckets: [[PhotoAsset]] = []
        var current: [PhotoAsset] = [sorted[0]]

        for asset in sorted.dropFirst() {
            let prev = current[current.count - 1]
            if shouldGroupTogether(prev, asset) {
                current.append(asset)
            } else {
                buckets.append(current)
                current = [asset]
            }
        }
        buckets.append(current)

        return buckets.enumerated().map { idx, bucket in
            let kind: GroupKind = bucket.count > 1 ? .burst : .single
            let bestID = bucket.max { ($0.sharpnessScore ?? -1) < ($1.sharpnessScore ?? -1) }?.id ?? bucket[0].id
            return PhotoGroup(
                id: "group-\(idx)-\(bucket[0].id)",
                kind: kind,
                assetIDs: bucket.map(\.id),
                recommendedAssetID: bestID,
                startDate: bucket.first?.metadata.captureDate,
                endDate: bucket.last?.metadata.captureDate
            )
        }
    }

    private func shouldGroupTogether(_ a: PhotoAsset, _ b: PhotoAsset) -> Bool {
        guard let da = a.metadata.captureDate, let db = b.metadata.captureDate else {
            return false
        }
        let gap = abs(db.timeIntervalSince(da))
        guard gap <= maxBurstGapSeconds else { return false }

        if let fa = a.metadata.focalLengthMM, let fb = b.metadata.focalLengthMM {
            if abs(fa - fb) > focalLengthToleranceMM { return false }
        }
        if let ma = a.metadata.cameraModel, let mb = b.metadata.cameraModel, ma != mb {
            return false
        }
        return true
    }
}
