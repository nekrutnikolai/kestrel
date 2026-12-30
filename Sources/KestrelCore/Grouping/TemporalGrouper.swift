import Foundation

/// Phase 0/1 temporal and optical-metadata auto-grouper.
///
/// Clusters rapidly captured frames with matching focal length and camera body
/// into burst candidates, nominating a recommended top-pick frame only after
/// sharpness scores have been evaluated.
public struct TemporalGrouper: Sendable {
    public var maxBurstGapSeconds: TimeInterval
    public var focalLengthToleranceMM: Double

    /// Creates a temporal burst grouper.
    ///
    /// Args:
    ///   maxBurstGapSeconds: Maximum elapsed seconds between consecutive shots in a burst (default `2.0`).
    ///   focalLengthToleranceMM: Maximum focal-length delta in millimeters within one group (default `2.0`).
    public init(maxBurstGapSeconds: TimeInterval = 2.0, focalLengthToleranceMM: Double = 2.0) {
        self.maxBurstGapSeconds = maxBurstGapSeconds
        self.focalLengthToleranceMM = focalLengthToleranceMM
    }

    /// Partitions photo assets into burst and single groups using capture cadence and optics.
    ///
    /// Note: `recommendedAssetID` is populated only when at least one asset in a multi-shot burst
    /// has a non-nil `sharpnessScore`, avoiding misleading crown badges on unranked bursts.
    ///
    /// Args:
    ///   assets: Unordered or ordered photo assets with extracted EXIF metadata.
    ///
    /// Returns:
    ///   Chronological `PhotoGroup` values.
    public func group(assets: [PhotoAsset]) -> [PhotoGroup] {
        guard !assets.isEmpty else { return [] }

        let sorted = assets.sorted(by: PhotoAsset.chronologicalOrder)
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

        var seenIDs = Set<String>()
        return buckets.enumerated().map { idx, bucket in
            let kind: GroupKind = bucket.count > 1 ? .burst : .single
            let recommendedID: String?
            if bucket.count > 1 {
                let scored = bucket.filter { $0.sharpnessScore != nil }
                recommendedID = scored.max { ($0.sharpnessScore ?? 0) < ($1.sharpnessScore ?? 0) }?.id
            } else {
                recommendedID = nil
            }

            let baseID = "group-\(bucket[0].id)"
            let uniqueID = seenIDs.insert(baseID).inserted ? baseID : "\(baseID)-\(idx)"

            return PhotoGroup(
                id: uniqueID,
                kind: kind,
                assetIDs: bucket.map(\.id),
                recommendedAssetID: recommendedID,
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
