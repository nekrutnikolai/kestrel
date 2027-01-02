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

        var autoIndexedAssets: [(index: Int, asset: PhotoAsset)] = []
        var manualOrder: [String] = []
        var manualBuckets: [String: (earliestIndex: Int, assets: [PhotoAsset])] = [:]

        for (index, asset) in sorted.enumerated() {
            if let manualID = asset.manualGroupID, !manualID.isEmpty {
                if manualBuckets[manualID] != nil {
                    manualBuckets[manualID]?.assets.append(asset)
                } else {
                    manualOrder.append(manualID)
                    manualBuckets[manualID] = (earliestIndex: index, assets: [asset])
                }
            } else {
                autoIndexedAssets.append((index: index, asset: asset))
            }
        }

        var autoBuckets: [(earliestIndex: Int, assets: [PhotoAsset])] = []
        if let firstAuto = autoIndexedAssets.first {
            var currentStartIndex = firstAuto.index
            var current: [PhotoAsset] = [firstAuto.asset]

            for entry in autoIndexedAssets.dropFirst() {
                let prev = current[current.count - 1]
                if shouldGroupTogether(prev, entry.asset) {
                    current.append(entry.asset)
                } else {
                    autoBuckets.append((earliestIndex: currentStartIndex, assets: current))
                    currentStartIndex = entry.index
                    current = [entry.asset]
                }
            }
            autoBuckets.append((earliestIndex: currentStartIndex, assets: current))
        }

        var seenIDs = Set<String>()
        var positionedGroups: [(earliestIndex: Int, group: PhotoGroup)] = []
        positionedGroups.reserveCapacity(manualOrder.count + autoBuckets.count)

        // Reserve manual group IDs first so an auto-group ID can never shadow a user-assigned manual ID.
        for (idx, manualID) in manualOrder.enumerated() {
            guard let entry = manualBuckets[manualID] else { continue }
            let bucket = entry.assets
            let kind = resolvedManualGroupKind(for: bucket)
            let recommendedID = recommendedAssetID(for: bucket, kind: kind)
            let uniqueID = makeUniqueID(manualID, fallbackIndex: idx, seenIDs: &seenIDs)

            positionedGroups.append((
                earliestIndex: entry.earliestIndex,
                group: PhotoGroup(
                    id: uniqueID,
                    kind: kind,
                    assetIDs: bucket.map(\.id),
                    recommendedAssetID: recommendedID,
                    startDate: bucket.first?.metadata.captureDate,
                    endDate: bucket.last?.metadata.captureDate
                )
            ))
        }

        for (idx, entry) in autoBuckets.enumerated() {
            let bucket = entry.assets
            let kind: GroupKind = bucket.count > 1 ? .burst : .single
            let recommendedID = recommendedAssetID(for: bucket, kind: kind)
            let baseID = "group-\(bucket[0].id)"
            let uniqueID = makeUniqueID(baseID, fallbackIndex: idx, seenIDs: &seenIDs)

            positionedGroups.append((
                earliestIndex: entry.earliestIndex,
                group: PhotoGroup(
                    id: uniqueID,
                    kind: kind,
                    assetIDs: bucket.map(\.id),
                    recommendedAssetID: recommendedID,
                    startDate: bucket.first?.metadata.captureDate,
                    endDate: bucket.last?.metadata.captureDate
                )
            ))
        }

        positionedGroups.sort { $0.earliestIndex < $1.earliestIndex }
        return positionedGroups.map(\.group)
    }

    private func resolvedManualGroupKind(for bucket: [PhotoAsset]) -> GroupKind {
        guard bucket.count > 1 else { return .single }
        var counts: [GroupKind: Int] = [:]
        var order: [GroupKind] = []
        for asset in bucket {
            guard let overrideKind = asset.groupKindOverride else { continue }
            if counts[overrideKind] == nil {
                order.append(overrideKind)
            }
            counts[overrideKind, default: 0] += 1
        }
        var bestKind: GroupKind?
        var bestCount = 0
        for candidate in order {
            let count = counts[candidate] ?? 0
            if count > bestCount {
                bestCount = count
                bestKind = candidate
            }
        }
        return bestKind ?? .burst
    }

    private func recommendedAssetID(for bucket: [PhotoAsset], kind: GroupKind) -> String? {
        guard kind == .burst, bucket.count > 1 else { return nil }
        let scored = bucket.filter { $0.sharpnessScore != nil }
        return scored.max { ($0.sharpnessScore ?? 0) < ($1.sharpnessScore ?? 0) }?.id
    }

    private func makeUniqueID(_ baseID: String, fallbackIndex: Int, seenIDs: inout Set<String>) -> String {
        if seenIDs.insert(baseID).inserted {
            return baseID
        }
        var candidate = "\(baseID)-\(fallbackIndex)"
        var extra = 1
        while !seenIDs.insert(candidate).inserted {
            candidate = "\(baseID)-\(fallbackIndex)-\(extra)"
            extra += 1
        }
        return candidate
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
