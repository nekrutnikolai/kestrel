import Foundation

/// Active drill-down filter applied when clicking a map cluster or chart bar in `Insights` (`⌘3`).
public struct InsightsDrilldownFilter: Equatable, Hashable, Sendable {
    public let title: String
    public let matchingGroupIDs: Set<String>

    /// Creates an Insights-to-Gallery drill-down filter.
    ///
    /// Args:
    ///   title: Human-readable filter chip label (e.g., `"600+ mm"` or `"American Kestrel"`).
    ///   matchingGroupIDs: Set of `PhotoGroup.id` values matching the clicked slice.
    public init(title: String, matchingGroupIDs: Set<String>) {
        self.title = title
        self.matchingGroupIDs = matchingGroupIDs
    }
}

/// Geotagged sighting cluster displayed on the `MapKit` sightings map in `Insights`.
public struct SightingMapCluster: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let latitude: Double
    public let longitude: Double
    public let representativeAssetID: String
    public let groupIDs: [String]
    public let primarySpeciesName: String?
    public let primaryTaxonGroup: String?

    /// Creates a clustered map pin model.
    public init(
        id: String,
        latitude: Double,
        longitude: Double,
        representativeAssetID: String,
        groupIDs: [String],
        primarySpeciesName: String?,
        primaryTaxonGroup: String?
    ) {
        self.id = id
        self.latitude = latitude
        self.longitude = longitude
        self.representativeAssetID = representativeAssetID
        self.groupIDs = groupIDs
        self.primarySpeciesName = primarySpeciesName
        self.primaryTaxonGroup = primaryTaxonGroup
    }

    /// Number of distinct photo groups (sightings) represented by this map pin.
    public var sightingCount: Int { groupIDs.count }
}

/// Ranked wildlife species distribution entry counted by distinct Sightings (Groups), not raw burst frames.
public struct SpeciesDistributionBin: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { label }
    public let label: String
    public let scientificName: String?
    public let taxonomicGroup: String?
    public let sightingGroupCount: Int
    public let totalFrameCount: Int
    public let matchingGroupIDs: Set<String>

    /// Creates a species distribution bin.
    public init(
        label: String,
        scientificName: String?,
        taxonomicGroup: String?,
        sightingGroupCount: Int,
        totalFrameCount: Int,
        matchingGroupIDs: Set<String>
    ) {
        self.label = label
        self.scientificName = scientificName
        self.taxonomicGroup = taxonomicGroup
        self.sightingGroupCount = sightingGroupCount
        self.totalFrameCount = totalFrameCount
        self.matchingGroupIDs = matchingGroupIDs
    }
}

/// Binned focal-length histogram bucket for the `Insights` optics chart.
public struct FocalLengthBin: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let label: String
    public let orderIndex: Int
    public let groupCount: Int
    public let photoCount: Int
    public let matchingGroupIDs: Set<String>

    /// Creates a focal-length histogram bucket.
    public init(
        id: String,
        label: String,
        orderIndex: Int,
        groupCount: Int,
        photoCount: Int,
        matchingGroupIDs: Set<String>
    ) {
        self.id = id
        self.label = label
        self.orderIndex = orderIndex
        self.groupCount = groupCount
        self.photoCount = photoCount
        self.matchingGroupIDs = matchingGroupIDs
    }
}

/// Camera body and lens combination usage bar for the `Insights` gear breakdown card.
public struct GearUsageBin: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { label }
    public let label: String
    public let photoCount: Int
    public let shareFraction: Double
    public let matchingGroupIDs: Set<String>

    /// Creates a camera/lens breakdown bin.
    public init(label: String, photoCount: Int, shareFraction: Double, matchingGroupIDs: Set<String>) {
        self.label = label
        self.photoCount = photoCount
        self.shareFraction = shareFraction
        self.matchingGroupIDs = matchingGroupIDs
    }
}

/// Complete aggregated shoot telemetry backing the `Insights` (`⌘3`) view.
public struct ShootInsightsSnapshot: Equatable, Sendable {
    public let totalPhotos: Int
    public let totalGroups: Int
    public let favoritePhotos: Int
    public let staleGPSExcludedCount: Int
    public let mapClusters: [SightingMapCluster]
    public let speciesBins: [SpeciesDistributionBin]
    public let familyBins: [SpeciesDistributionBin]
    public let focalLengthBins: [FocalLengthBin]
    public let gearBins: [GearUsageBin]

    /// Whether at least one valid, non-stale geotagged sighting exists (controls map auto-collapse).
    public var hasValidGeotags: Bool { !mapClusters.isEmpty }

    public static let empty = ShootInsightsSnapshot(
        totalPhotos: 0,
        totalGroups: 0,
        favoritePhotos: 0,
        staleGPSExcludedCount: 0,
        mapClusters: [],
        speciesBins: [],
        familyBins: [],
        focalLengthBins: [],
        gearBins: []
    )

    /// Creates a shoot insights snapshot.
    public init(
        totalPhotos: Int,
        totalGroups: Int,
        favoritePhotos: Int,
        staleGPSExcludedCount: Int,
        mapClusters: [SightingMapCluster],
        speciesBins: [SpeciesDistributionBin],
        familyBins: [SpeciesDistributionBin] = [],
        focalLengthBins: [FocalLengthBin],
        gearBins: [GearUsageBin]
    ) {
        self.totalPhotos = totalPhotos
        self.totalGroups = totalGroups
        self.favoritePhotos = favoritePhotos
        self.staleGPSExcludedCount = staleGPSExcludedCount
        self.mapClusters = mapClusters
        self.speciesBins = speciesBins
        self.familyBins = familyBins
        self.focalLengthBins = focalLengthBins
        self.gearBins = gearBins
    }
}

/// Pure value-type analytics engine computing `ShootInsightsSnapshot` from `PhotoAsset` and `PhotoGroup`.
///
/// Explicitly excludes vanity telemetry (shutter/aperture/ISO charts), filters `>24h` stale camera GPS fixes,
/// and counts wildlife distribution by **distinct Sightings (Groups)** rather than raw burst frame counts.
public enum ShootInsightsAggregator {
    private static let focalBuckets: [(id: String, label: String, min: Double, max: Double)] = [
        ("lt35", "<35 mm", 0, 35),
        ("35_85", "35–85 mm", 35, 85),
        ("85_200", "85–200 mm", 85, 200),
        ("200_400", "200–400 mm", 200, 400),
        ("400_600", "400–600 mm", 400, 600),
        ("600plus", "600+ mm", 600, .infinity)
    ]

    /// Computes an `Insights` snapshot over the given visible groups and assets.
    ///
    /// Args:
    ///   groups: Visible `PhotoGroup` collection (respecting active search filters such as `Favorites`).
    ///   assetsByID: Lookup dictionary mapping `PhotoAsset.id` to `PhotoAsset`.
    ///   predictionsByAssetID: Optional detailed `SpeciesPrediction` lookup keyed by `PhotoAsset.id`.
    ///
    /// Returns:
    ///   Aggregated `ShootInsightsSnapshot` ready for instant `MapKit` and `SwiftCharts` rendering.
    public static func aggregate(
        groups: [PhotoGroup],
        assetsByID: [String: PhotoAsset],
        predictionsByAssetID: [String: SpeciesPrediction] = [:]
    ) -> ShootInsightsSnapshot {
        guard !groups.isEmpty else { return .empty }

        var totalPhotos = 0
        var nonEmptyGroupCount = 0
        var favoritePhotos = 0
        var staleGPSCount = 0

        // Spatial grid (~0.005 deg ~= 500 m) for lightweight deterministic clustering,
        // adaptively coarsened up to 2.0 deg on large multi-region 100k libraries so MapKit never mounts >200 pins.
        struct GridAccum {
            var sumLat: Double = 0
            var sumLon: Double = 0
            var count: Int = 0
            var repAssetID: String
            var groupIDs: [String] = []
            var speciesName: String?
            var taxonGroup: String?
        }
        var gridClusters: [String: GridAccum] = [:]

        struct SpeciesAccum {
            var scientificName: String?
            var taxonGroup: String?
            var groupIDs: Set<String> = []
            var frameCount: Int = 0
        }
        var speciesMap: [String: SpeciesAccum] = [:]
        var familyMap: [String: SpeciesAccum] = [:]

        var focalPhotoCounts = [Int](repeating: 0, count: focalBuckets.count)
        var focalGroupSets = [Set<String>](repeating: [], count: focalBuckets.count)

        var gearPhotoCounts: [String: Int] = [:]
        var gearGroupSets: [String: Set<String>] = [:]

        for group in groups {
            var firstMember: PhotoAsset?
            var memberCount = 0
            var groupSpeciesLabel: String?
            var groupScientific: String?
            var groupTaxon: String?
            var groupFamilyLabel: String?

            // Single in-place pass over `group.assetIDs` (zero intermediate `[PhotoAsset]` heap allocations).
            for assetID in group.assetIDs {
                guard let member = assetsByID[assetID] else { continue }
                if firstMember == nil {
                    firstMember = member
                }
                memberCount &+= 1
                if member.isFavorite {
                    favoritePhotos &+= 1
                }

                // 1. Group-level Species & Family Sighting tally (1 burst = 1 wildlife sighting).
                if groupSpeciesLabel == nil {
                    if let pred = predictionsByAssetID[member.id], pred.primary.isWildlife {
                        groupSpeciesLabel = pred.primary.commonName
                        groupScientific = pred.primary.scientificName
                        groupTaxon = pred.primary.taxonomicGroup
                        if let fam = pred.primary.familyName, !fam.isEmpty {
                            groupFamilyLabel = fam
                        } else if pred.primary.rank == .family {
                            groupFamilyLabel = pred.primary.scientificName.isEmpty ? pred.primary.commonName : pred.primary.scientificName
                        } else if let savedFam = member.speciesFamily, !savedFam.isEmpty {
                            groupFamilyLabel = savedFam
                        }
                    } else if let label = member.speciesLabel, !label.isEmpty {
                        groupSpeciesLabel = label
                        if let savedFam = member.speciesFamily, !savedFam.isEmpty {
                            groupFamilyLabel = savedFam
                        }
                    }
                }

                // 3. Per-photo Optics & Gear accounting with group drill-down links.
                if let fl = member.metadata.focalLengthMM, fl > 0 {
                    if let bIdx = focalBuckets.firstIndex(where: { fl >= $0.min && fl < $0.max }) {
                        focalPhotoCounts[bIdx] &+= 1
                        focalGroupSets[bIdx].insert(group.id)
                    }
                }

                if let gearLabel = formatGearLabel(for: member.metadata) {
                    gearPhotoCounts[gearLabel, default: 0] &+= 1
                    gearGroupSets[gearLabel, default: []].insert(group.id)
                }
            }

            guard let fallbackPrimary = firstMember, memberCount > 0 else { continue }
            totalPhotos &+= memberCount
            nonEmptyGroupCount &+= 1

            if let speciesLabel = groupSpeciesLabel {
                var entry = speciesMap[speciesLabel] ?? SpeciesAccum(scientificName: groupScientific, taxonGroup: groupTaxon)
                entry.groupIDs.insert(group.id)
                entry.frameCount &+= memberCount
                if entry.scientificName == nil { entry.scientificName = groupScientific }
                if entry.taxonGroup == nil { entry.taxonGroup = groupTaxon }
                speciesMap[speciesLabel] = entry
            }
            if let familyLabel = groupFamilyLabel {
                var fEntry = familyMap[familyLabel] ?? SpeciesAccum(scientificName: familyLabel, taxonGroup: groupTaxon)
                fEntry.groupIDs.insert(group.id)
                fEntry.frameCount &+= memberCount
                if fEntry.taxonGroup == nil { fEntry.taxonGroup = groupTaxon }
                familyMap[familyLabel] = fEntry
            }

            // 2. Group-level Geotag pin (excluding stale >24h GPS fixes and near-(0,0) null-island glitches).
            let primaryAsset = group.primaryAssetID.flatMap { assetsByID[$0] } ?? fallbackPrimary
            if let lat = primaryAsset.metadata.latitude,
               let lon = primaryAsset.metadata.longitude,
               abs(lat) <= 90, abs(lon) <= 180,
               !(abs(lat) < 0.0001 && abs(lon) < 0.0001) {
                if primaryAsset.metadata.hasLikelyStaleGPSFix {
                    staleGPSCount &+= 1
                } else {
                    let qLat = Int((lat / 0.005).rounded())
                    let qLon = Int((lon / 0.005).rounded())
                    let key = "\(qLat):\(qLon)"
                    var acc = gridClusters[key] ?? GridAccum(repAssetID: primaryAsset.id)
                    acc.sumLat += lat
                    acc.sumLon += lon
                    acc.count &+= 1
                    acc.groupIDs.append(group.id)
                    if acc.speciesName == nil { acc.speciesName = groupSpeciesLabel }
                    if acc.taxonGroup == nil { acc.taxonGroup = groupTaxon }
                    gridClusters[key] = acc
                }
            }
        }

        // Adaptively coarsen cluster grid when >200 fine clusters exist across a large multi-region library
        // so MapKit stays silky-smooth (`<= 200` interactive SwiftUI Annotation views).
        let coarseSteps: [Double] = [0.025, 0.1, 0.5, 2.0, 5.0]
        var resolvedClusters = gridClusters
        for step in coarseSteps where resolvedClusters.count > 200 {
            var merged: [String: GridAccum] = [:]
            merged.reserveCapacity(min(resolvedClusters.count, 256))
            for (_, child) in resolvedClusters.sorted(by: { $0.key < $1.key }) {
                let meanLat = child.sumLat / Double(max(child.count, 1))
                let meanLon = child.sumLon / Double(max(child.count, 1))
                let qLat = Int((meanLat / step).rounded())
                let qLon = Int((meanLon / step).rounded())
                let key = "\(qLat):\(qLon)"
                if var existing = merged[key] {
                    existing.sumLat += child.sumLat
                    existing.sumLon += child.sumLon
                    existing.count += child.count
                    existing.groupIDs.append(contentsOf: child.groupIDs)
                    if existing.speciesName == nil { existing.speciesName = child.speciesName }
                    if existing.taxonGroup == nil { existing.taxonGroup = child.taxonGroup }
                    merged[key] = existing
                } else {
                    merged[key] = child
                }
            }
            resolvedClusters = merged
        }

        let mapClusters: [SightingMapCluster] = resolvedClusters
            .sorted { $0.key < $1.key }
            .map { key, acc in
                SightingMapCluster(
                    id: "cluster-\(key)",
                    latitude: acc.sumLat / Double(max(acc.count, 1)),
                    longitude: acc.sumLon / Double(max(acc.count, 1)),
                    representativeAssetID: acc.repAssetID,
                    groupIDs: acc.groupIDs,
                    primarySpeciesName: acc.speciesName,
                    primaryTaxonGroup: acc.taxonGroup
                )
            }

        let speciesBins: [SpeciesDistributionBin] = speciesMap
            .map { label, acc in
                SpeciesDistributionBin(
                    label: label,
                    scientificName: acc.scientificName,
                    taxonomicGroup: acc.taxonGroup,
                    sightingGroupCount: acc.groupIDs.count,
                    totalFrameCount: acc.frameCount,
                    matchingGroupIDs: acc.groupIDs
                )
            }
            .sorted {
                if $0.sightingGroupCount != $1.sightingGroupCount {
                    return $0.sightingGroupCount > $1.sightingGroupCount
                }
                return $0.label < $1.label
            }

        let familyBins: [SpeciesDistributionBin] = familyMap
            .map { label, acc in
                SpeciesDistributionBin(
                    label: label,
                    scientificName: acc.scientificName,
                    taxonomicGroup: acc.taxonGroup,
                    sightingGroupCount: acc.groupIDs.count,
                    totalFrameCount: acc.frameCount,
                    matchingGroupIDs: acc.groupIDs
                )
            }
            .sorted {
                if $0.sightingGroupCount != $1.sightingGroupCount {
                    return $0.sightingGroupCount > $1.sightingGroupCount
                }
                return $0.label < $1.label
            }

        let focalBins: [FocalLengthBin] = focalBuckets.enumerated().compactMap { idx, spec in
            guard focalPhotoCounts[idx] > 0 else { return nil }
            return FocalLengthBin(
                id: spec.id,
                label: spec.label,
                orderIndex: idx,
                groupCount: focalGroupSets[idx].count,
                photoCount: focalPhotoCounts[idx],
                matchingGroupIDs: focalGroupSets[idx]
            )
        }

        let totalGearPhotos = max(1, gearPhotoCounts.values.reduce(0, +))
        let gearBins: [GearUsageBin] = gearPhotoCounts
            .map { label, count in
                GearUsageBin(
                    label: label,
                    photoCount: count,
                    shareFraction: Double(count) / Double(totalGearPhotos),
                    matchingGroupIDs: gearGroupSets[label] ?? []
                )
            }
            .sorted {
                if $0.photoCount != $1.photoCount { return $0.photoCount > $1.photoCount }
                return $0.label < $1.label
            }

        return ShootInsightsSnapshot(
            totalPhotos: totalPhotos,
            totalGroups: nonEmptyGroupCount,
            favoritePhotos: favoritePhotos,
            staleGPSExcludedCount: staleGPSCount,
            mapClusters: mapClusters,
            speciesBins: speciesBins,
            familyBins: familyBins,
            focalLengthBins: focalBins,
            gearBins: gearBins
        )
    }

    private static func formatGearLabel(for meta: EXIFMetadata) -> String? {
        let cam = meta.cameraModel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let lens = meta.lensModel?.trimmingCharacters(in: .whitespacesAndNewlines)
        switch (cam?.isEmpty == false ? cam : nil, lens?.isEmpty == false ? lens : nil) {
        case let (c?, l?): return "\(c) · \(l)"
        case let (c?, nil): return c
        case let (nil, l?): return l
        case (nil, nil): return nil
        }
    }
}
