import CoreGraphics
import Foundation
import KestrelCore
import Vision

/// Phase 1 multi-signal auto-grouping and subject-aware burst ranking service for Kestrel.
///
/// Implements the four-stage pipeline specified in Kestrel's architecture:
/// 1. **Stage 1 (Temporal & Optical Partitioning):** Groups chronologically ordered assets into
///    candidate episodes using EXIF timestamps, camera model, and focal length (`maxBurstGapSeconds`,
///    plus a wider configurable episode window for methodical focus brackets and panorama sweeps).
/// 2. **Stage 2 (Visual, Registration & Tile Focus-Shift Analysis):** On multi-frame episodes when
///    `loadPreview` is supplied, extracts Apple Vision `VNGenerateImageFeaturePrintRequest` distances,
///    `VNTranslationalImageRegistrationRequest` normalized translation vectors, and Accelerate `vDSP`
///    spatial tile-sharpness profiles.
/// 3. **Stage 3 (Coherent Sub-Episode Classification):** Splits visually/geometrically incoherent
///    boundaries and classifies coherent clusters into `.focusBracket`, `.panorama`, `.burst`, or `.single`.
/// 4. **Stage 4 (Subject-Aware Burst Ranking):** Scores multi-frame `.burst` groups by combining
///    subject-masked `VisionAnalyzer.estimateSharpness` (`75%`), exposure clipping health (`15%`), and
///    framing/aesthetics (`10%`).
public struct MultiSignalGroupingService: GroupingService, Sendable {
    public let configuration: GroupingConfiguration
    private let visionAnalyzer: VisionAnalyzer
    private let signalExtractor: FrameSignalExtractor

    /// Creates a multi-signal grouping and burst-ranking service.
    ///
    /// Args:
    ///   configuration: Thresholds and ranking weights (defaults match Phase 1 specifications).
    ///   visionAnalyzer: Apple Vision / Accelerate analyzer used for FeaturePrints and subject sharpness.
    public init(
        configuration: GroupingConfiguration = GroupingConfiguration(),
        visionAnalyzer: VisionAnalyzer = VisionAnalyzer()
    ) {
        self.configuration = configuration
        self.visionAnalyzer = visionAnalyzer
        self.signalExtractor = FrameSignalExtractor()
    }

    // MARK: - GroupingService: Stage 1-3 Classification

    /// Partitions and classifies assets into `.focusBracket`, `.panorama`, `.burst`, and `.single` groups.
    ///
    /// When `loadPreview` is `nil`, falls back to fast temporal and optical partitioning (`maxBurstGapSeconds`,
    /// camera model, and focal length). When `loadPreview` is provided, runs Stage 2 visual, registration,
    /// and Accelerate tile focus-shift analysis on every multi-frame candidate episode and cleanly splits
    /// incoherent transitions.
    ///
    /// Note: Assets carrying a non-empty `manualGroupID` are partitioned out before Stage 1–3 so they
    /// remain locked in their combined `PhotoGroup` regardless of time gaps, camera/lens differences,
    /// preview availability, or task cancellation. `recommendedAssetID` is assigned only when real
    /// sharpness scores already exist on member assets; unranked bursts keep `recommendedAssetID == nil`
    /// until `rankBursts` executes. Honors `Task.isCancelled`.
    ///
    /// Args:
    ///   assets: Unordered or ordered photo assets with extracted EXIF metadata.
    ///   maxBurstGapSeconds: Maximum inter-frame cadence (seconds) treated as a rapid burst.
    ///   loadPreview: Optional async loader returning a Tier 1 preview `CGImage` for visual/geometric analysis.
    ///
    /// Returns:
    ///   Chronologically ordered `PhotoGroup` clusters.
    public func classifyGroups(
        assets: [PhotoAsset],
        maxBurstGapSeconds: TimeInterval,
        loadPreview: (@Sendable (PhotoAsset) async throws -> CGImage)?
    ) async -> [PhotoGroup] {
        guard !assets.isEmpty else { return [] }

        let sorted = assets.sorted(by: PhotoAsset.chronologicalOrder)

        var autoAssets: [PhotoAsset] = []
        autoAssets.reserveCapacity(sorted.count)
        var manualBucketOrder: [String] = []
        var manualBuckets: [String: (earliestIndex: Int, assets: [PhotoAsset])] = [:]
        var assetIndexByID: [String: Int] = [:]
        assetIndexByID.reserveCapacity(sorted.count)

        for (index, asset) in sorted.enumerated() {
            if assetIndexByID[asset.id] == nil {
                assetIndexByID[asset.id] = index
            }
            if let manualID = asset.manualGroupID, !manualID.isEmpty {
                if manualBuckets[manualID] == nil {
                    manualBucketOrder.append(manualID)
                    manualBuckets[manualID] = (earliestIndex: index, assets: [asset])
                } else {
                    manualBuckets[manualID]?.assets.append(asset)
                }
            } else {
                autoAssets.append(asset)
            }
        }

        let reservedIDs = Set(manualBuckets.keys)
        let autoGroups: [PhotoGroup]
        if autoAssets.isEmpty {
            autoGroups = []
        } else if let loadPreview {
            // Stage 1: Build wider candidate episodes to capture methodical focus brackets and panorama sweeps.
            let episodeWindow = max(configuration.maxEpisodeGapSeconds, maxBurstGapSeconds)
            let candidateEpisodes = partitionTemporalBuckets(
                autoAssets,
                maxGapSeconds: episodeWindow,
                requireFocalMatchOnWideGap: true,
                rapidBurstGapSeconds: maxBurstGapSeconds
            )

            var classifiedClusters: [([PhotoAsset], GroupKind)] = []
            classifiedClusters.reserveCapacity(candidateEpisodes.count)

            for episode in candidateEpisodes {
                if episode.count <= 1 {
                    classifiedClusters.append((episode, .single))
                    continue
                }

                if Task.isCancelled {
                    // Honor cancellation gracefully by falling back to strict rapid-burst temporal buckets.
                    let fallback = partitionTemporalBuckets(
                        episode,
                        maxGapSeconds: maxBurstGapSeconds,
                        requireFocalMatchOnWideGap: false
                    )
                    for bucket in fallback {
                        classifiedClusters.append((bucket, bucket.count > 1 ? .burst : .single))
                    }
                    continue
                }

                let subClusters = await analyzeAndClassifyEpisode(
                    episode,
                    maxBurstGapSeconds: maxBurstGapSeconds,
                    loadPreview: loadPreview
                )
                classifiedClusters.append(contentsOf: subClusters)
            }

            autoGroups = materializeGroups(from: classifiedClusters, reservedIDs: reservedIDs)
        } else {
            // Without preview access, fall back to strict temporal + optical burst partitioning.
            let buckets = partitionTemporalBuckets(
                autoAssets,
                maxGapSeconds: maxBurstGapSeconds,
                requireFocalMatchOnWideGap: false
            )
            autoGroups = materializeGroups(
                from: buckets.map { ($0, $0.count > 1 ? .burst : .single) },
                reservedIDs: reservedIDs
            )
        }

        guard !manualBucketOrder.isEmpty else {
            return autoGroups
        }

        var merged: [(earliestIndex: Int, group: PhotoGroup)] = []
        merged.reserveCapacity(autoGroups.count + manualBucketOrder.count)

        for group in autoGroups {
            let earliestIndex = group.assetIDs.compactMap { assetIndexByID[$0] }.min() ?? Int.max
            merged.append((earliestIndex: earliestIndex, group: group))
        }

        for manualID in manualBucketOrder {
            guard let bucket = manualBuckets[manualID] else { continue }
            let group = materializeManualGroup(id: manualID, members: bucket.assets)
            merged.append((earliestIndex: bucket.earliestIndex, group: group))
        }

        merged.sort { lhs, rhs in
            if lhs.earliestIndex != rhs.earliestIndex {
                return lhs.earliestIndex < rhs.earliestIndex
            }
            return lhs.group.id < rhs.group.id
        }
        return merged.map(\.group)
    }

    // MARK: - GroupingService: Stage 4 Subject-Aware Burst Ranking

    /// Ranks all multi-frame `.burst` groups using subject-masked sharpness, exposure clipping health,
    /// and framing/aesthetics.
    ///
    /// Combines subject-masked `VisionAnalyzer.estimateSharpness` (`75%`), exposure clipping health (`15%`),
    /// and framing/aesthetics (`10%`, using `CalculateImageAestheticsScoresRequest` on macOS 15+
    /// with center-weighted composition fallback) into a `0...100` composite score.
    ///
    /// Note: Assigns `recommendedAssetID` strictly when real computed (or pre-existing) scores exist.
    /// Checks `Task.isCancelled` between bursts and frames to support instant user cancellation.
    ///
    /// Args:
    ///   assets: Full asset collection referenced by `groups`.
    ///   groups: Classified `PhotoGroup` values to rank.
    ///   loadPreview: Async loader returning a Tier 1 preview `CGImage` for each burst frame.
    ///
    /// Returns:
    ///   Tuple containing updated `PhotoGroup` values (with `recommendedAssetID` populated for scored bursts)
    ///   and a dictionary mapping each scored `PhotoAsset.id` to its `0...100` composite quality score.
    public func rankBursts(
        assets: [PhotoAsset],
        groups: [PhotoGroup],
        loadPreview: @Sendable (PhotoAsset) async throws -> CGImage
    ) async -> (groups: [PhotoGroup], scores: [String: Double]) {
        let assetLookup = Dictionary(uniqueKeysWithValues: assets.map { ($0.id, $0) })
        var updatedGroups = groups
        var allScores: [String: Double] = [:]

        let rawSharpnessWeight = (configuration.burstSharpnessWeight.isFinite && configuration.burstSharpnessWeight >= 0)
            ? configuration.burstSharpnessWeight : 0.75
        let rawExposureWeight = (configuration.burstExposureWeight.isFinite && configuration.burstExposureWeight >= 0)
            ? configuration.burstExposureWeight : 0.15
        let rawAestheticsWeight = (configuration.burstAestheticsWeight.isFinite && configuration.burstAestheticsWeight >= 0)
            ? configuration.burstAestheticsWeight : 0.10
        let totalWeight = rawSharpnessWeight + rawExposureWeight + rawAestheticsWeight
        let (wSharpness, wExposure, wAesthetics): (Double, Double, Double) = totalWeight > 1e-6
            ? (rawSharpnessWeight / totalWeight, rawExposureWeight / totalWeight, rawAestheticsWeight / totalWeight)
            : (0.75, 0.15, 0.10)

        for idx in updatedGroups.indices {
            guard updatedGroups[idx].kind == .burst, updatedGroups[idx].assetIDs.count > 1 else {
                continue
            }
            if Task.isCancelled { break }

            let members = updatedGroups[idx].assetIDs.compactMap { assetLookup[$0] }
            guard members.count > 1 else { continue }

            struct RawFrameMetrics {
                let assetID: String
                let rawSharpness: Double
                let exposureHealth: Double
                let framingAesthetics: Double
            }

            var measured: [RawFrameMetrics] = []
            measured.reserveCapacity(members.count)

            for member in members {
                if Task.isCancelled { break }
                guard let preview = try? await loadPreview(member) else { continue }
                if Task.isCancelled { break }

                let subjectBounds = signalExtractor.extractSubjectBounds(from: preview)
                let sharedGrayBuffer = VisionAnalyzer.makeAspectPreservingGrayscaleBuffer(from: preview, maxEdge: 512)
                let paddedROI: CGRect? = subjectBounds.map { bounds in
                    let minX = max(0.0, bounds.minX - 0.03)
                    let minY = max(0.0, bounds.minY - 0.03)
                    let maxX = min(1.0, bounds.maxX + 0.03)
                    let maxY = min(1.0, bounds.maxY + 0.03)
                    return CGRect(
                        x: minX,
                        y: minY,
                        width: max(0.01, maxX - minX),
                        height: max(0.01, maxY - minY)
                    )
                }

                let rawSharpness: Double
                let exposureHealth: Double
                if let sharedGrayBuffer {
                    rawSharpness = visionAnalyzer.estimateSharpness(from: sharedGrayBuffer, roiNormalized: paddedROI)
                    exposureHealth = signalExtractor.computeExposureHealth(from: sharedGrayBuffer, subjectBounds: subjectBounds)
                } else {
                    rawSharpness = visionAnalyzer.estimateSharpness(of: preview, roiNormalized: paddedROI)
                    exposureHealth = signalExtractor.computeExposureHealth(of: preview, subjectBounds: subjectBounds)
                }

                let framingAesthetics = await signalExtractor.computeFramingAndAestheticsScore(
                    of: preview,
                    grayscaleBuffer: sharedGrayBuffer,
                    subjectBounds: subjectBounds
                )

                measured.append(
                    RawFrameMetrics(
                        assetID: member.id,
                        rawSharpness: rawSharpness.isFinite ? max(0.0, rawSharpness) : 0.0,
                        exposureHealth: exposureHealth.isFinite ? max(0.0, min(1.0, exposureHealth)) : 0.5,
                        framingAesthetics: framingAesthetics.isFinite ? max(0.0, min(1.0, framingAesthetics)) : 0.5
                    )
                )
            }

            // Do not commit partial or skewed relative scores when cancelled mid-burst.
            if Task.isCancelled { break }

            if !measured.isEmpty {
                let burstMaxSharpness = measured.map(\.rawSharpness).max() ?? 0.0
                var bestID: String?
                var bestScore = -Double.greatestFiniteMagnitude

                for item in measured {
                    let relativeSharpness = burstMaxSharpness > 1e-6
                        ? (item.rawSharpness / burstMaxSharpness)
                        : 0.0
                    let absoluteSharpness = min(1.0, log1p(item.rawSharpness) / log1p(3500.0))
                    let sharpnessComponent = burstMaxSharpness > 1e-6
                        ? (0.65 * relativeSharpness + 0.35 * absoluteSharpness)
                        : 0.0

                    let composite = 100.0 * (
                        wSharpness * sharpnessComponent
                        + wExposure * item.exposureHealth
                        + wAesthetics * item.framingAesthetics
                    )
                    let clamped = composite.isFinite ? max(0.0, min(100.0, composite)) : 0.0
                    allScores[item.assetID] = clamped

                    if clamped > bestScore {
                        bestScore = clamped
                        bestID = item.assetID
                    }
                }

                updatedGroups[idx].recommendedAssetID = bestID
            } else {
                // Only assign a recommendation if pre-existing real scores are already present on members.
                let preScored = members.compactMap { member -> (String, Double)? in
                    guard let score = member.sharpnessScore else { return nil }
                    return (member.id, score)
                }
                for (id, score) in preScored {
                    allScores[id] = score
                }
                updatedGroups[idx].recommendedAssetID = preScored.max { $0.1 < $1.1 }?.0
            }
        }

        return (updatedGroups, allScores)
    }

    // MARK: - GroupingService: Non-Destructive Group Overrides

    /// Splits a group non-destructively immediately before `beforeAssetID`, preserving member order and metadata.
    ///
    /// Args:
    ///   group: Existing `PhotoGroup` to split.
    ///   beforeAssetID: First asset ID belonging to the right-hand split group.
    ///
    /// Returns:
    ///   Two chronologically ordered `PhotoGroup` values, or `[group]` if `beforeAssetID` cannot split the group.
    public func splitGroup(_ group: PhotoGroup, beforeAssetID: String) -> [PhotoGroup] {
        guard let splitIdx = group.assetIDs.firstIndex(of: beforeAssetID), splitIdx > 0 else {
            return [group]
        }

        let leftIDs = Array(group.assetIDs[..<splitIdx])
        let rightIDs = Array(group.assetIDs[splitIdx...])

        let leftKind: GroupKind = leftIDs.count > 1 ? group.kind : .single
        let rightKind: GroupKind = rightIDs.count > 1 ? group.kind : .single

        let leftRec: String? = (leftIDs.count > 1 && group.recommendedAssetID.map(leftIDs.contains) == true)
            ? group.recommendedAssetID
            : nil
        let rightRec: String? = (rightIDs.count > 1 && group.recommendedAssetID.map(rightIDs.contains) == true)
            ? group.recommendedAssetID
            : nil

        let leftEndDate: Date?
        let rightStartDate: Date?
        switch (group.startDate, group.endDate) {
        case let (start?, end?):
            let totalDuration = end.timeIntervalSince(start)
            let totalSteps = Double(max(1, group.assetIDs.count - 1))
            leftEndDate = leftIDs.count == 1
                ? start
                : start.addingTimeInterval(totalDuration * Double(splitIdx - 1) / totalSteps)
            rightStartDate = rightIDs.count == 1
                ? end
                : start.addingTimeInterval(totalDuration * Double(splitIdx) / totalSteps)
        case let (start?, nil):
            leftEndDate = start
            rightStartDate = start
        case let (nil, end?):
            leftEndDate = end
            rightStartDate = end
        case (nil, nil):
            leftEndDate = nil
            rightStartDate = nil
        }

        let left = PhotoGroup(
            id: "\(group.id)-a",
            kind: leftKind,
            assetIDs: leftIDs,
            recommendedAssetID: leftRec,
            startDate: group.startDate,
            endDate: leftEndDate,
            customTitle: group.customTitle
        )
        let right = PhotoGroup(
            id: "\(group.id)-b",
            kind: rightKind,
            assetIDs: rightIDs,
            recommendedAssetID: rightRec,
            startDate: rightStartDate,
            endDate: group.endDate,
            customTitle: group.customTitle
        )
        return [left, right]
    }

    /// Merges selected groups non-destructively in chronological order while preserving metadata.
    ///
    /// Args:
    ///   selectedGroups: Groups to combine.
    ///   kind: Optional explicit `GroupKind` override; when `nil`, inherits a shared multi-frame kind or defaults to `.burst`.
    ///
    /// Returns:
    ///   A merged `PhotoGroup`, or `nil` when `selectedGroups` is empty.
    public func mergeGroups(_ selectedGroups: [PhotoGroup], as kind: GroupKind? = nil) -> PhotoGroup? {
        guard !selectedGroups.isEmpty else { return nil }

        let ordered = selectedGroups.sorted { lhs, rhs in
            let lDate = lhs.startDate ?? lhs.endDate
            let rDate = rhs.startDate ?? rhs.endDate
            switch (lDate, rDate) {
            case let (l?, r?) where l != r:
                return l < r
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            default:
                return lhs.id < rhs.id
            }
        }

        var seen = Set<String>()
        var combinedIDs: [String] = []
        for group in ordered {
            for id in group.assetIDs where seen.insert(id).inserted {
                combinedIDs.append(id)
            }
        }
        guard !combinedIDs.isEmpty else { return nil }

        let resolvedKind: GroupKind
        if let kind {
            resolvedKind = kind
        } else if combinedIDs.count <= 1 {
            resolvedKind = .single
        } else {
            let nonSingleKinds = Set(ordered.map(\.kind).filter { $0 != .single })
            resolvedKind = nonSingleKinds.count == 1 ? (nonSingleKinds.first ?? .burst) : .burst
        }

        let inheritedRec: String?
        if resolvedKind == .burst && combinedIDs.count > 1 {
            inheritedRec = ordered.compactMap(\.recommendedAssetID).first(where: { seen.contains($0) })
        } else {
            inheritedRec = nil
        }

        return PhotoGroup(
            id: "merged-\(ordered[0].id)",
            kind: resolvedKind,
            assetIDs: combinedIDs,
            recommendedAssetID: inheritedRec,
            startDate: ordered.compactMap(\.startDate).min(),
            endDate: ordered.compactMap(\.endDate).max(),
            customTitle: ordered.compactMap(\.customTitle).first
        )
    }

    /// Reclassifies an existing group non-destructively to a user-specified `GroupKind`.
    ///
    /// Args:
    ///   group: Target `PhotoGroup`.
    ///   kind: Desired `GroupKind` override.
    ///
    /// Returns:
    ///   Updated `PhotoGroup` with identical membership and preserved metadata.
    public func reclassifyGroup(_ group: PhotoGroup, to kind: GroupKind) -> PhotoGroup {
        var copy = group
        copy.kind = kind
        if kind != .burst {
            copy.recommendedAssetID = nil
        }
        return copy
    }

    /// Computes a spatial tile-sharpness profile for a single preview `CGImage`.
    ///
    /// Args:
    ///   cgImage: Preview image to profile.
    ///
    /// Returns:
    ///   An $N \times N$ `TileSharpnessProfile` computed with Accelerate `vDSP`, or `nil` if rasterization fails.
    public func computeTileSharpnessProfile(of cgImage: CGImage) -> TileSharpnessProfile? {
        guard let buffer = signalExtractor.makeGrayscaleBuffer(from: cgImage) else {
            return nil
        }
        return signalExtractor.computeTileSharpnessProfile(
            from: buffer,
            gridSize: configuration.tileGridSize
        )
    }

    // MARK: - Stage 1 Implementation

    private func partitionTemporalBuckets(
        _ sorted: [PhotoAsset],
        maxGapSeconds: TimeInterval,
        requireFocalMatchOnWideGap: Bool,
        rapidBurstGapSeconds: TimeInterval = 2.0
    ) -> [[PhotoAsset]] {
        guard !sorted.isEmpty else { return [] }

        var buckets: [[PhotoAsset]] = []
        var current: [PhotoAsset] = [sorted[0]]

        for asset in sorted.dropFirst() {
            let prev = current[current.count - 1]
            if shouldJoinTemporalBucket(
                prev,
                asset,
                maxGapSeconds: maxGapSeconds,
                requireFocalMatchOnWideGap: requireFocalMatchOnWideGap,
                rapidBurstGapSeconds: rapidBurstGapSeconds
            ) {
                current.append(asset)
            } else {
                buckets.append(current)
                current = [asset]
            }
        }
        buckets.append(current)
        return buckets
    }

    private func shouldJoinTemporalBucket(
        _ a: PhotoAsset,
        _ b: PhotoAsset,
        maxGapSeconds: TimeInterval,
        requireFocalMatchOnWideGap: Bool,
        rapidBurstGapSeconds: TimeInterval
    ) -> Bool {
        // Manually grouped assets must never leak into temporal buckets.
        if !(a.manualGroupID?.isEmpty ?? true) || !(b.manualGroupID?.isEmpty ?? true) {
            return false
        }
        // Explicit `.single` overrides must never be absorbed into multi-frame buckets.
        if a.groupKindOverride == .single || b.groupKindOverride == .single {
            return false
        }
        // Conflicting explicit user overrides must stay cleanly partitioned.
        if let oa = a.groupKindOverride, let ob = b.groupKindOverride, oa != ob {
            return false
        }

        guard let da = a.metadata.captureDate, let db = b.metadata.captureDate else {
            return false
        }
        let gap = abs(db.timeIntervalSince(da))
        let hasSharedOverride = a.groupKindOverride != nil && a.groupKindOverride == b.groupKindOverride
        let effectiveMaxGap = hasSharedOverride
            ? max(maxGapSeconds, configuration.maxEpisodeGapSeconds)
            : maxGapSeconds
        guard gap <= effectiveMaxGap else { return false }

        if let ma = normalizedCameraKey(a.metadata), let mb = normalizedCameraKey(b.metadata), ma != mb {
            return false
        }

        if !hasSharedOverride {
            switch (a.metadata.focalLengthMM, b.metadata.focalLengthMM) {
            case let (fa?, fb?):
                if abs(fa - fb) > configuration.focalLengthToleranceMM {
                    return false
                }
            case (_?, nil), (nil, _?):
                // Missing focal length on only one frame is allowed for rapid bursts, not wide episodes.
                if requireFocalMatchOnWideGap && gap > rapidBurstGapSeconds {
                    return false
                }
            case (nil, nil):
                break
            }
        }

        return true
    }

    private func normalizedCameraKey(_ metadata: EXIFMetadata) -> String? {
        if let model = metadata.cameraModel?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty {
            return model.lowercased()
        }
        if let make = metadata.cameraMake?.trimmingCharacters(in: .whitespacesAndNewlines), !make.isEmpty {
            return make.lowercased()
        }
        return nil
    }

    // MARK: - Stage 2 & 3 Implementation

    private struct ConsecutiveEdgeSignals {
        let timeGap: TimeInterval
        let timestampsQuantized: Bool
        let focalMatches: Bool
        let orientationMatches: Bool
        let featureDistance: Double?
        let translation: CGVector?
        let translationMagnitude: Double?
        let isotropicTranslation: CGVector?
        let isotropicMagnitude: Double?
        let overlapAgreement: Double?
        let focusShift: PairwiseFocusShiftMetrics?
        let previewLoadedBoth: Bool
    }

    private func analyzeAndClassifyEpisode(
        _ episode: [PhotoAsset],
        maxBurstGapSeconds: TimeInterval,
        loadPreview: @Sendable (PhotoAsset) async throws -> CGImage
    ) async -> [([PhotoAsset], GroupKind)] {
        let n = episode.count
        guard n >= 2 else { return [(episode, .single)] }

        var profiles = [TileSharpnessProfile?](repeating: nil, count: n)
        var edges: [ConsecutiveEdgeSignals] = []
        edges.reserveCapacity(n - 1)

        var prevImage: CGImage?
        var prevBuffer: WorkingGrayscaleBuffer?
        var prevFeaturePrint: VNFeaturePrintObservation?
        var prevOrientation: Bool?

        for i in 0..<n {
            if Task.isCancelled {
                let fallback = partitionTemporalBuckets(
                    episode,
                    maxGapSeconds: maxBurstGapSeconds,
                    requireFocalMatchOnWideGap: false
                )
                return fallback.map { ($0, $0.count > 1 ? .burst : .single) }
            }

            let asset = episode[i]
            let currImage = try? await loadPreview(asset)
            let currBuffer = currImage.flatMap { signalExtractor.makeGrayscaleBuffer(from: $0) }
            let currProfile = currBuffer.map {
                signalExtractor.computeTileSharpnessProfile(from: $0, gridSize: configuration.tileGridSize)
            }
            let currFeaturePrint = currImage.flatMap { try? visionAnalyzer.featurePrint(for: $0) }
            let currOrientation = resolvedLandscapeFlag(asset: asset, preview: currImage)
            profiles[i] = currProfile

            if i > 0 {
                let prevAsset = episode[i - 1]
                let gap = timeGapSeconds(prevAsset, asset)
                let quantized = areTimestampsWholeSecondQuantized(prevAsset, asset)
                let focalOK = focalLengthsConsistent(prevAsset.metadata.focalLengthMM, asset.metadata.focalLengthMM)
                let orientOK: Bool = {
                    if let pO = prevOrientation, let cO = currOrientation {
                        return pO == cO
                    }
                    return true
                }()

                let featureDist = signalExtractor.normalizedFeatureDistance(
                    from: prevFeaturePrint,
                    to: currFeaturePrint,
                    fallbackPrevBuffer: prevBuffer,
                    fallbackCurrBuffer: currBuffer
                )

                var translation: CGVector?
                var transMag: Double?
                var isoTranslation: CGVector?
                var isoMag: Double?
                var overlapAgreement: Double?
                if let pImg = prevImage, let cImg = currImage {
                    if let vec = signalExtractor.computeNormalizedTranslation(
                        reference: pImg,
                        target: cImg,
                        fallbackPrevBuffer: prevBuffer,
                        fallbackCurrBuffer: currBuffer
                    ) {
                        translation = vec
                        transMag = hypot(vec.dx, vec.dy)
                        let iso = isotropicVector(for: vec, asset: prevAsset, preview: pImg)
                        isoTranslation = iso
                        isoMag = hypot(iso.dx, iso.dy)
                        if let pBuf = prevBuffer, let cBuf = currBuffer {
                            overlapAgreement = signalExtractor.verifyOverlapAgreement(
                                prevBuffer: pBuf,
                                currBuffer: cBuf,
                                normalizedTranslation: vec
                            )
                        }
                    }
                }

                let focusShift: PairwiseFocusShiftMetrics?
                if let pProf = profiles[i - 1], let cProf = currProfile {
                    focusShift = signalExtractor.measurePairwiseFocusShift(from: pProf, to: cProf)
                } else {
                    focusShift = nil
                }

                edges.append(
                    ConsecutiveEdgeSignals(
                        timeGap: gap,
                        timestampsQuantized: quantized,
                        focalMatches: focalOK,
                        orientationMatches: orientOK,
                        featureDistance: featureDist,
                        translation: translation,
                        translationMagnitude: transMag,
                        isotropicTranslation: isoTranslation,
                        isotropicMagnitude: isoMag,
                        overlapAgreement: overlapAgreement,
                        focusShift: focusShift,
                        previewLoadedBoth: prevImage != nil && currImage != nil
                    )
                )
            }

            prevImage = currImage
            prevBuffer = currBuffer
            prevFeaturePrint = currFeaturePrint
            prevOrientation = currOrientation
        }

        // Step 3A: Split incoherent transitions first so unrelated shots become standalone `.single` groups.
        let coherentRanges = splitCoherentSubRanges(
            episode: episode,
            edges: edges,
            maxBurstGapSeconds: maxBurstGapSeconds
        )

        var results: [([PhotoAsset], GroupKind)] = []
        for range in coherentRanges {
            let subClusters = classifyCoherentRange(
                range,
                episode: episode,
                profiles: profiles,
                edges: edges,
                maxBurstGapSeconds: maxBurstGapSeconds
            )
            results.append(contentsOf: subClusters)
        }
        return results
    }

    private func splitCoherentSubRanges(
        episode: [PhotoAsset],
        edges: [ConsecutiveEdgeSignals],
        maxBurstGapSeconds: TimeInterval
    ) -> [Range<Int>] {
        let count = episode.count
        var ranges: [Range<Int>] = []
        var runStart = 0

        for i in 0..<edges.count {
            let lhs = episode[i]
            let rhs = episode[i + 1]
            if shouldForceSplitByOverride(lhs, rhs) {
                ranges.append(runStart..<(i + 1))
                runStart = i + 1
                continue
            }
            let preserveUserOverride = hasSharedGroupKindOverride(
                lhs,
                rhs,
                timeGap: edges[i].timeGap,
                maxBurstGapSeconds: maxBurstGapSeconds
            )
            if !preserveUserOverride && !isEdgeCoherent(edges[i], maxBurstGapSeconds: maxBurstGapSeconds) {
                ranges.append(runStart..<(i + 1))
                runStart = i + 1
            }
        }
        ranges.append(runStart..<count)
        return ranges
    }

    private func isEdgeCoherent(
        _ edge: ConsecutiveEdgeSignals,
        maxBurstGapSeconds: TimeInterval
    ) -> Bool {
        // If preview decoding failed, fall back to strict rapid-burst cadence.
        guard edge.previewLoadedBoth else {
            return edge.timeGap <= maxBurstGapSeconds && edge.focalMatches
        }

        if isFocusBracketCandidateEdge(edge) {
            return true
        }
        if isPanoramaCandidateEdge(edge) {
            return true
        }
        if isBurstCandidateEdge(edge, maxBurstGapSeconds: maxBurstGapSeconds) {
            return true
        }
        return false
    }

    private func isFocusBracketCandidateEdge(_ edge: ConsecutiveEdgeSignals) -> Bool {
        guard edge.focalMatches, edge.orientationMatches else { return false }
        guard let mag = edge.translationMagnitude, mag < configuration.focusBracketMaxTranslation else {
            return false
        }
        if let dist = edge.featureDistance, dist > configuration.focusBracketMaxFeatureDistance {
            return false
        }
        return true
    }

    private func isPanoramaCandidateEdge(_ edge: ConsecutiveEdgeSignals) -> Bool {
        guard edge.focalMatches, edge.orientationMatches else { return false }
        guard let mag = edge.isotropicMagnitude ?? edge.translationMagnitude,
              mag >= configuration.panoramaMinTranslation,
              mag <= configuration.panoramaMaxTranslation else {
            return false
        }
        if edge.timeGap.isFinite, edge.timeGap < .greatestFiniteMagnitude {
            // Allow 0s steps when EXIF timestamps lack subsecond precision; range-level cadence check validates overall sweep speed.
            let allowQuantizedZeroGap = edge.timestampsQuantized && edge.timeGap < 0.001
            if !allowQuantizedZeroGap {
                guard edge.timeGap >= configuration.panoramaMinStepDurationSeconds else {
                    return false
                }
            }
        }
        if let dist = edge.featureDistance, dist > configuration.panoramaMaxFeatureDistance {
            return false
        }
        if let agreement = edge.overlapAgreement, agreement < configuration.panoramaMinOverlapAgreement {
            return false
        }
        return true
    }

    private func isBurstCandidateEdge(
        _ edge: ConsecutiveEdgeSignals,
        maxBurstGapSeconds: TimeInterval
    ) -> Bool {
        if edge.timeGap <= maxBurstGapSeconds {
            if let dist = edge.featureDistance {
                return dist <= configuration.burstRapidMaxFeatureDistance
            }
            return true
        }
        // Slower cadence inside the wider episode window requires high perceptual similarity.
        if let dist = edge.featureDistance, dist <= configuration.burstSimilarMaxFeatureDistance {
            if let mag = edge.translationMagnitude {
                return mag <= 0.28
            }
            return true
        }
        return false
    }

    private func classifyCoherentRange(
        _ range: Range<Int>,
        episode: [PhotoAsset],
        profiles: [TileSharpnessProfile?],
        edges: [ConsecutiveEdgeSignals],
        maxBurstGapSeconds: TimeInterval
    ) -> [([PhotoAsset], GroupKind)] {
        let len = range.count
        if len <= 1 {
            return [(Array(episode[range]), .single)]
        }

        // Honor uniform user overrides across the range before automatic classification or splitting.
        if let uniformOverride = uniformGroupKindOverride(range, episode: episode) {
            if uniformOverride == .single {
                return range.map { ([episode[$0]], .single) }
            }
            return [(Array(episode[range]), uniformOverride)]
        }

        // Direct whole-range classification first (the common case for clean shoots).
        if isFocusBracketRange(range, episode: episode, profiles: profiles, edges: edges) {
            return [(Array(episode[range]), .focusBracket)]
        }
        if isPanoramaRange(range, episode: episode, edges: edges) {
            return [(Array(episode[range]), .panorama)]
        }

        // Handle mixed coherent episodes (e.g., a 3-frame focus bracket or panorama sweep immediately
        // adjacent to a burst at the same focal length) by peeling off high-confidence specialized runs.
        if len >= 4 {
            if let splitResult = splitMixedSpecializedRuns(
                range,
                episode: episode,
                profiles: profiles,
                edges: edges,
                maxBurstGapSeconds: maxBurstGapSeconds
            ) {
                return splitResult
            }
        }

        // Otherwise validate burst coherence across the run, splitting any wide-gap non-burst step.
        let burstSubRanges = splitByBurstCoherence(
            range: range,
            episode: episode,
            edges: edges,
            maxBurstGapSeconds: maxBurstGapSeconds
        )
        return burstSubRanges.map { subRange in
            (Array(episode[subRange]), subRange.count > 1 ? .burst : .single)
        }
    }

    /// Determines whether `range` is an unambiguous `>= 3`-slice locked-frame focus-bracket sweep.
    ///
    /// Note:
    ///   Follows a strict burst-first policy: 2-frame pairs and any sequence with motion-blurred global
    ///   sharpness collapse or incomplete depth-zone trade-offs always fall through to `.burst`.
    ///
    /// Args:
    ///   range: Candidate contiguous index range inside `episode`.
    ///   episode: Chronologically ordered assets in the optical episode.
    ///   profiles: Spatial tile sharpness profiles aligned with `episode`.
    ///   edges: Consecutive pairwise registration, feature distance, and focus-shift signals.
    ///
    /// Returns:
    ///   `true` only when all `>= 3` frames are locked (`< focusBracketMaxTranslation`) and exhibit
    ///   global sharpness stability plus every spatial focus-plane sweep criterion.
    private func isFocusBracketRange(
        _ range: Range<Int>,
        episode: [PhotoAsset],
        profiles: [TileSharpnessProfile?],
        edges: [ConsecutiveEdgeSignals]
    ) -> Bool {
        let len = range.count
        guard len >= 3 else { return false }
        guard focalLengthsConsistentAcrossRange(range, episode: episode) else { return false }

        for edgeIdx in range.lowerBound..<(range.upperBound - 1) {
            guard isFocusBracketCandidateEdge(edges[edgeIdx]) else {
                return false
            }
        }

        let runProfiles = range.compactMap { profiles[$0] }
        guard runProfiles.count == len else { return false }

        // Reject sequences where one frame is globally motion-blurred rather than trading focus planes.
        let meanSharpnesses = runProfiles.map(\.meanSharpness)
        guard let minMeanSharpness = meanSharpnesses.min(),
              let maxMeanSharpness = meanSharpnesses.max(),
              maxMeanSharpness > 1e-6,
              minMeanSharpness >= 0.35 * maxMeanSharpness else {
            return false
        }

        let summary = signalExtractor.analyzeRunFocusShift(profiles: runProfiles)

        let hasDistributionShift = summary.meanDistributionDelta >= configuration.focusShiftMinDistributionDelta
            || summary.sequenceDistributionSpan >= configuration.focusShiftMinDistributionDelta * 1.45
        let hasBidirectionalTradeoff = summary.bidirectionalPairCount >= max(1, (len - 1) / 2)
            || summary.hasSequenceBidirectionalFlip
        let hasSpatialProgression = summary.maxCentroidExcursion >= 0.08
            || (summary.modulatedTileFraction >= 0.18 && summary.hasSequenceBidirectionalFlip)

        return summary.distinctWinningFrames >= min(3, len)
            && summary.modulatedTileFraction >= 0.14
            && hasDistributionShift
            && hasBidirectionalTradeoff
            && hasSpatialProgression
    }

    /// Determines whether `range` is an unambiguous `>= 3`-frame deliberate panorama sweep.
    ///
    /// Note:
    ///   Enforces Kestrel's burst-first policy: 2-frame pairs, telephoto sequences above
    ///   `panoramaMaxFocalLengthMM` in 35mm-equivalent focal length (e.g. `135–600 mm` wildlife panning),
    ///   rapid continuous-drive shutter bursts, low-overlap moving-subject pans, and erratic diagonal drift
    ///   all fall through to `.burst`.
    ///
    /// Args:
    ///   range: Candidate contiguous index range inside `episode`.
    ///   episode: Chronologically ordered assets in the optical episode.
    ///   edges: Consecutive pairwise registration, feature distance, and overlap signals.
    ///
    /// Returns:
    ///   `true` only when all `>= 3` frames satisfy focal-length, cadence, overlap, directional,
    ///   step-consistency, cumulative-span, and perpendicular-drift criteria.
    private func isPanoramaRange(
        _ range: Range<Int>,
        episode: [PhotoAsset],
        edges: [ConsecutiveEdgeSignals]
    ) -> Bool {
        let len = range.count
        guard len >= 3 else { return false }
        guard focalLengthsConsistentAcrossRange(range, episode: episode) else { return false }

        // Telephoto guard: compare 35mm-equivalent focal length so APS-C / MFT telephoto lenses default to `.burst`.
        let focals35mm = range.compactMap { episode[$0].metadata.resolved35mmFocalLengthMM }
        if focals35mm.contains(where: { $0 > configuration.panoramaMaxFocalLengthMM }) {
            return false
        }

        var vectors: [CGVector] = []
        vectors.reserveCapacity(len - 1)
        var finiteGaps: [TimeInterval] = []
        finiteGaps.reserveCapacity(len - 1)
        var allQuantized = true

        for edgeIdx in range.lowerBound..<(range.upperBound - 1) {
            let edge = edges[edgeIdx]
            guard isPanoramaCandidateEdge(edge), let vec = edge.isotropicTranslation ?? edge.translation else {
                return false
            }
            vectors.append(vec)
            if edge.timeGap.isFinite, edge.timeGap < .greatestFiniteMagnitude {
                finiteGaps.append(edge.timeGap)
                if !edge.timestampsQuantized {
                    allQuantized = false
                }
            }
        }

        // Median / average cadence guard: handle 1-second EXIF timestamp quantization cleanly while still
        // rejecting rapid continuous-drive shutter bursts.
        if !finiteGaps.isEmpty {
            if allQuantized {
                let totalSpan = finiteGaps.reduce(0, +)
                let avgGap = totalSpan / Double(finiteGaps.count)
                guard avgGap >= configuration.panoramaMinMedianStepDurationSeconds else {
                    return false
                }
            } else {
                let sortedGaps = finiteGaps.sorted()
                let mid = sortedGaps.count / 2
                let medianGap: TimeInterval = sortedGaps.count.isMultiple(of: 2)
                    ? 0.5 * (sortedGaps[mid - 1] + sortedGaps[mid])
                    : sortedGaps[mid]
                guard medianGap >= configuration.panoramaMinMedianStepDurationSeconds else {
                    return false
                }
            }
        }

        // Every consecutive pair of translation vectors must move monotonically along a consistent direction.
        for i in 0..<(vectors.count - 1) {
            let cosSim = directionCosine(vectors[i], vectors[i + 1])
            guard cosSim >= configuration.panoramaMinDirectionCosine else {
                return false
            }
        }

        // Step-size consistency guard: reject runs mixing tiny jitters with large recompositions.
        let stepMags = vectors.map { hypot($0.dx, $0.dy) }
        let minStep = stepMags.min() ?? 0
        let maxStep = stepMags.max() ?? 0
        guard maxStep > 1e-6, (minStep / maxStep) >= 0.35 else {
            return false
        }

        // Cumulative span guard: net sweep must cover a substantial fraction of the frame and exceed single steps.
        let totalDX = vectors.map(\.dx).reduce(0, +)
        let totalDY = vectors.map(\.dy).reduce(0, +)
        let totalMag = hypot(totalDX, totalDY)
        guard totalMag >= max(configuration.panoramaMinCumulativeSpan, maxStep * 1.45) else {
            return false
        }

        // Perpendicular drift guard: reject erratic diagonal wildlife tracking around the net sweep axis.
        let ux = totalDX / totalMag
        let uy = totalDY / totalMag
        let px = -uy
        let py = ux
        let totalPerpExcursion = vectors.reduce(0.0) { acc, v in
            acc + abs(v.dx * px + v.dy * py)
        }
        guard (totalPerpExcursion / totalMag) <= 0.22 else {
            return false
        }

        return true
    }

    private func splitMixedSpecializedRuns(
        _ range: Range<Int>,
        episode: [PhotoAsset],
        profiles: [TileSharpnessProfile?],
        edges: [ConsecutiveEdgeSignals],
        maxBurstGapSeconds: TimeInterval
    ) -> [([PhotoAsset], GroupKind)]? {
        // Scan for contiguous >= 3-frame panorama or focus-bracket sub-runs inside a mixed episode.
        var segments: [(Range<Int>, GroupKind?)] = []
        var cursor = range.lowerBound

        while cursor < range.upperBound {
            if episode[cursor].groupKindOverride == .single {
                segments.append((cursor..<(cursor + 1), .single))
                cursor += 1
                continue
            }

            // Try longest monotonic panorama run starting at cursor (min 3 frames).
            var panoEnd = cursor
            while panoEnd + 1 < range.upperBound
                && !shouldForceSplitByOverride(episode[panoEnd], episode[panoEnd + 1])
                && isPanoramaCandidateEdge(edges[panoEnd]) {
                if panoEnd > cursor,
                   let vPrev = edges[panoEnd - 1].isotropicTranslation ?? edges[panoEnd - 1].translation,
                   let vCurr = edges[panoEnd].isotropicTranslation ?? edges[panoEnd].translation,
                   directionCosine(vPrev, vCurr) < configuration.panoramaMinDirectionCosine {
                    break
                }
                panoEnd += 1
            }
            if (panoEnd - cursor + 1) >= 3,
               isPanoramaRange(cursor..<(panoEnd + 1), episode: episode, edges: edges) {
                let candidateSlice = Array(episode[cursor..<(panoEnd + 1)])
                let resolved = resolvedOverrideKind(for: candidateSlice, defaultKind: .panorama)
                segments.append((cursor..<(panoEnd + 1), resolved))
                cursor = panoEnd + 1
                continue
            }

            // Try longest stationary focus-bracket run starting at cursor (min 3 frames).
            var focusEnd = cursor
            while focusEnd + 1 < range.upperBound
                && !shouldForceSplitByOverride(episode[focusEnd], episode[focusEnd + 1])
                && isFocusBracketCandidateEdge(edges[focusEnd]) {
                focusEnd += 1
            }
            if (focusEnd - cursor + 1) >= 3,
               isFocusBracketRange(cursor..<(focusEnd + 1), episode: episode, profiles: profiles, edges: edges) {
                let candidateSlice = Array(episode[cursor..<(focusEnd + 1)])
                let resolved = resolvedOverrideKind(for: candidateSlice, defaultKind: .focusBracket)
                segments.append((cursor..<(focusEnd + 1), resolved))
                cursor = focusEnd + 1
                continue
            }

            // Otherwise advance by one frame into a generic segment.
            if let last = segments.last, last.1 == nil,
               !shouldForceSplitByOverride(episode[cursor - 1], episode[cursor]) {
                segments[segments.count - 1] = (last.0.lowerBound..<(cursor + 1), nil)
            } else {
                segments.append((cursor..<(cursor + 1), nil))
            }
            cursor += 1
        }

        guard segments.contains(where: { $0.1 != nil }) else { return nil }

        var output: [([PhotoAsset], GroupKind)] = []
        for (segRange, explicitKind) in segments {
            if let kind = explicitKind {
                output.append((Array(episode[segRange]), kind))
            } else {
                let burstSubs = splitByBurstCoherence(
                    range: segRange,
                    episode: episode,
                    edges: edges,
                    maxBurstGapSeconds: maxBurstGapSeconds
                )
                for sub in burstSubs {
                    output.append((Array(episode[sub]), sub.count > 1 ? .burst : .single))
                }
            }
        }
        return output
    }

    private func splitByBurstCoherence(
        range: Range<Int>,
        episode: [PhotoAsset],
        edges: [ConsecutiveEdgeSignals],
        maxBurstGapSeconds: TimeInterval
    ) -> [Range<Int>] {
        guard range.count > 1 else { return [range] }
        var result: [Range<Int>] = []
        var start = range.lowerBound
        for edgeIdx in range.lowerBound..<(range.upperBound - 1) {
            let lhs = episode[edgeIdx]
            let rhs = episode[edgeIdx + 1]
            if shouldForceSplitByOverride(lhs, rhs) {
                result.append(start..<(edgeIdx + 1))
                start = edgeIdx + 1
                continue
            }
            let preserveUserOverride = hasSharedGroupKindOverride(
                lhs,
                rhs,
                timeGap: edges[edgeIdx].timeGap,
                maxBurstGapSeconds: maxBurstGapSeconds
            )
            if !preserveUserOverride && !isBurstCandidateEdge(edges[edgeIdx], maxBurstGapSeconds: maxBurstGapSeconds) {
                result.append(start..<(edgeIdx + 1))
                start = edgeIdx + 1
            }
        }
        result.append(start..<range.upperBound)
        return result
    }

    // MARK: - Helpers

    /// Resolves the effective `GroupKind` for a cluster by honoring persisted `PhotoAsset.groupKindOverride`
    /// values over automatic classification when a strict majority of members agree.
    ///
    /// Args:
    ///   members: Ordered `PhotoAsset` members belonging to the candidate cluster.
    ///   defaultKind: Automatically classified `GroupKind` prior to applying user overrides.
    ///
    /// Returns:
    ///   `.single` for 0–1 member clusters; the winning user-overridden `GroupKind` (including `.single`)
    ///   when strictly more than half of `members` carry that override; otherwise `defaultKind`.
    private func resolvedOverrideKind(
        for members: [PhotoAsset],
        defaultKind: GroupKind
    ) -> GroupKind {
        guard members.count > 1 else { return .single }

        let overrides = members.compactMap(\.groupKindOverride)
        guard !overrides.isEmpty else { return defaultKind }

        var counts: [GroupKind: Int] = [:]
        for kind in overrides {
            counts[kind, default: 0] += 1
        }

        let ranked = counts.sorted { $0.value > $1.value }
        if let top = ranked.first,
           top.value * 2 > members.count,
           (ranked.count == 1 || top.value > ranked[1].value) {
            return top.key
        }

        return defaultKind
    }

    private func shouldForceSplitByOverride(_ lhs: PhotoAsset, _ rhs: PhotoAsset) -> Bool {
        if lhs.groupKindOverride == .single || rhs.groupKindOverride == .single {
            return true
        }
        if let lo = lhs.groupKindOverride, let ro = rhs.groupKindOverride, lo != ro {
            return true
        }
        return false
    }

    /// Checks whether two consecutive assets share an identical non-nil user `groupKindOverride`
    /// within the episode temporal window so background refinement never splits a user-locked group.
    ///
    /// Args:
    ///   lhs: Preceding asset in the episode.
    ///   rhs: Following asset in the episode.
    ///   timeGap: Inter-frame timestamp delta in seconds.
    ///   maxBurstGapSeconds: Configured rapid-burst cadence window in seconds.
    ///
    /// Returns:
    ///   `true` when both assets share the same non-single `groupKindOverride` within the episode window.
    private func hasSharedGroupKindOverride(
        _ lhs: PhotoAsset,
        _ rhs: PhotoAsset,
        timeGap: TimeInterval,
        maxBurstGapSeconds: TimeInterval
    ) -> Bool {
        guard let lhsOverride = lhs.groupKindOverride,
              let rhsOverride = rhs.groupKindOverride,
              lhsOverride == rhsOverride,
              lhsOverride != .single else {
            return false
        }
        return timeGap <= max(maxBurstGapSeconds, configuration.maxEpisodeGapSeconds)
    }

    private func uniformGroupKindOverride(_ range: Range<Int>, episode: [PhotoAsset]) -> GroupKind? {
        guard range.count > 1,
              let firstOverride = episode[range.lowerBound].groupKindOverride else {
            return nil
        }
        for idx in (range.lowerBound + 1)..<range.upperBound {
            if episode[idx].groupKindOverride != firstOverride {
                return nil
            }
        }
        return firstOverride
    }

    private func resolvedManualGroupKind(for members: [PhotoAsset]) -> GroupKind {
        guard members.count > 1 else { return .single }

        var counts: [GroupKind: Int] = [:]
        var firstSeenOrder: [GroupKind] = []
        for member in members {
            guard let overrideKind = member.groupKindOverride else { continue }
            if counts[overrideKind] == nil {
                firstSeenOrder.append(overrideKind)
            }
            counts[overrideKind, default: 0] += 1
        }

        guard !firstSeenOrder.isEmpty else { return .burst }

        var winningKind: GroupKind = .burst
        var winningCount = 0
        for candidate in firstSeenOrder {
            let count = counts[candidate, default: 0]
            if count > winningCount {
                winningCount = count
                winningKind = candidate
            }
        }
        return winningKind
    }

    private func materializeManualGroup(id: String, members: [PhotoAsset]) -> PhotoGroup {
        let kind = resolvedManualGroupKind(for: members)
        let recommendedID: String?
        if kind == .burst && members.count > 1 {
            recommendedID = members
                .compactMap { member in member.sharpnessScore.map { (member.id, $0) } }
                .max { $0.1 < $1.1 }?.0
        } else {
            recommendedID = nil
        }

        return PhotoGroup(
            id: id,
            kind: kind,
            assetIDs: members.map(\.id),
            recommendedAssetID: recommendedID,
            startDate: members.compactMap(\.metadata.captureDate).min(),
            endDate: members.compactMap(\.metadata.captureDate).max()
        )
    }

    private func makeUniqueGroupID(base: String, suffix: String, seenIDs: inout Set<String>) -> String {
        if seenIDs.insert(base).inserted {
            return base
        }
        var candidate = "\(base)-\(suffix)"
        var attempt = 2
        while !seenIDs.insert(candidate).inserted {
            candidate = "\(base)-\(suffix)-\(attempt)"
            attempt += 1
        }
        return candidate
    }

    private func materializeGroups(
        from clusters: [([PhotoAsset], GroupKind)],
        reservedIDs: Set<String> = []
    ) -> [PhotoGroup] {
        var seenIDs = reservedIDs
        var output: [PhotoGroup] = []
        output.reserveCapacity(clusters.count)

        for (idx, entry) in clusters.enumerated() {
            let (members, defaultKind) = entry
            guard let first = members.first else { continue }

            let kind = resolvedOverrideKind(for: members, defaultKind: defaultKind)

            // If `.single` override won on a multi-frame cluster, emit each member as its own `.single` group.
            if kind == .single && members.count > 1 {
                for (subIdx, member) in members.enumerated() {
                    let uniqueID = makeUniqueGroupID(
                        base: "group-\(member.id)",
                        suffix: "\(idx)-\(subIdx)",
                        seenIDs: &seenIDs
                    )
                    output.append(
                        PhotoGroup(
                            id: uniqueID,
                            kind: .single,
                            assetIDs: [member.id],
                            recommendedAssetID: nil,
                            startDate: member.metadata.captureDate,
                            endDate: member.metadata.captureDate
                        )
                    )
                }
                continue
            }

            let recommendedID: String?
            if kind == .burst && members.count > 1 {
                let preScored = members.filter { $0.sharpnessScore != nil }
                recommendedID = preScored.max { ($0.sharpnessScore ?? 0) < ($1.sharpnessScore ?? 0) }?.id
            } else {
                recommendedID = nil
            }

            let uniqueID = makeUniqueGroupID(
                base: "group-\(first.id)",
                suffix: "\(idx)",
                seenIDs: &seenIDs
            )

            output.append(
                PhotoGroup(
                    id: uniqueID,
                    kind: kind,
                    assetIDs: members.map(\.id),
                    recommendedAssetID: recommendedID,
                    startDate: members.compactMap(\.metadata.captureDate).min(),
                    endDate: members.compactMap(\.metadata.captureDate).max()
                )
            )
        }
        return output
    }

    private func areTimestampsWholeSecondQuantized(_ a: PhotoAsset, _ b: PhotoAsset) -> Bool {
        guard let da = a.metadata.captureDate, let db = b.metadata.captureDate else {
            return false
        }
        let ta = da.timeIntervalSince1970
        let tb = db.timeIntervalSince1970
        return abs(ta - ta.rounded()) < 1e-3 && abs(tb - tb.rounded()) < 1e-3
    }

    private func isotropicVector(for normalized: CGVector, asset: PhotoAsset, preview: CGImage?) -> CGVector {
        let w: Double
        let h: Double
        if let img = preview, img.width > 0, img.height > 0 {
            w = Double(img.width)
            h = Double(img.height)
        } else if let pw = asset.metadata.pixelWidth, let ph = asset.metadata.pixelHeight, pw > 0, ph > 0 {
            w = Double(pw)
            h = Double(ph)
        } else {
            return normalized
        }
        let longest = max(w, h)
        guard longest > 0 else { return normalized }
        return CGVector(dx: normalized.dx * (w / longest), dy: normalized.dy * (h / longest))
    }

    private func timeGapSeconds(_ a: PhotoAsset, _ b: PhotoAsset) -> TimeInterval {
        guard let da = a.metadata.captureDate, let db = b.metadata.captureDate else {
            return .greatestFiniteMagnitude
        }
        return abs(db.timeIntervalSince(da))
    }

    private func focalLengthsConsistent(_ fa: Double?, _ fb: Double?) -> Bool {
        switch (fa, fb) {
        case let (a?, b?):
            return abs(a - b) <= configuration.focalLengthToleranceMM
        case (nil, nil):
            return true
        case (_?, nil), (nil, _?):
            return false
        }
    }

    private func focalLengthsConsistentAcrossRange(_ range: Range<Int>, episode: [PhotoAsset]) -> Bool {
        let focals = range.compactMap { episode[$0].metadata.focalLengthMM }
        guard focals.count >= 2 else { return focals.isEmpty || focals.count == range.count }
        guard focals.count == range.count else { return false }
        let minF = focals.min() ?? 0
        let maxF = focals.max() ?? 0
        return (maxF - minF) <= configuration.focalLengthToleranceMM
    }

    private func resolvedLandscapeFlag(asset: PhotoAsset, preview: CGImage?) -> Bool? {
        if let img = preview, img.width > 0, img.height > 0, img.width != img.height {
            return img.width > img.height
        }
        if let w = asset.metadata.pixelWidth, let h = asset.metadata.pixelHeight, w > 0, h > 0, w != h {
            return w > h
        }
        return nil
    }

    private func directionCosine(_ a: CGVector, _ b: CGVector) -> Double {
        let magA = hypot(a.dx, a.dy)
        let magB = hypot(b.dx, b.dy)
        guard magA > 1e-6, magB > 1e-6 else { return -1.0 }
        return (a.dx * b.dx + a.dy * b.dy) / (magA * magB)
    }
}
