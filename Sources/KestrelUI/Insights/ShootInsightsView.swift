import Charts
import CoreGraphics
import KestrelCore
import MapKit
import SwiftUI

/// Transient pointer hover state for interactive rows and bars inside `ShootInsightsView`.
///
/// Backed by `@Observable` so row hover highlights remain responsive without `@State`.
@MainActor
@Observable
private final class InsightsInteractionModel {
    var hoveredSpeciesID: String?
    var hoveredFocalID: String?
    var hoveredGearID: String?
    var hoveredClusterID: String?
    var showFamiliesMode: Bool = false
    var mapCameraPosition: MapCameraPosition = .automatic
}

/// Interactive Shoot Insights & Sightings Map view (`⌘3`) scoped to the active shoot and toolbar filter.
///
/// Strictly implements the audited minimalist design specification:
/// 1. Interactive `MapKit` sightings map with circular keyframe thumbnail pins (auto-collapses into a
///    calm 1-line note when zero valid non-stale geotags exist — never plotting a `(0°, 0°)` ocean).
/// 2. Three actionable `SwiftCharts` / proportional breakdown cards below the map:
///    - **Wildlife Sightings:** Ranked by distinct Sightings (Groups) so 30fps bursts never skew counts.
///    - **Focal Length Reach:** Native `Charts.Chart` `BarMark` distribution (`<35` .. `600+ mm`).
///    - **Camera & Lens:** Proportional body + lens combination breakdown.
/// 3. Every map cluster, species bar, focal-length bin, and gear row drills directly into a filtered Gallery.
public struct ShootInsightsView: View {
    private static let surfaceColor = Color(red: 0.118, green: 0.118, blue: 0.125)

    @Bindable var state: KestrelAppState
    private let interaction = InsightsInteractionModel()

    /// Creates the Shoot Insights & Sightings Map view.
    ///
    /// Args:
    ///   state: Shared `@MainActor` `KestrelAppState` coordinator.
    public init(state: KestrelAppState) {
        self.state = state
    }

    public var body: some View {
        let snapshot = state.currentInsightsSnapshot
        let assetsByID = state.assetsByIDSnapshot

        ZStack {
            Self.surfaceColor

            if state.isLoadingSource && state.groups.isEmpty {
                ProgressView()
                    .controlSize(.regular)
            } else if state.groups.isEmpty {
                emptyShootPlaceholder
            } else {
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 16) {
                        headerStrip(snapshot: snapshot)

                        if snapshot.hasValidGeotags {
                            sightingsMapCard(snapshot: snapshot, assetsByID: assetsByID)
                        } else {
                            collapsedNoGPSNotice(staleExcludedCount: snapshot.staleGPSExcludedCount)
                        }

                        analyticsCardGrid(snapshot: snapshot)
                    }
                    .padding(20)
                }
            }
        }
        .environment(\.colorScheme, .dark)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Shoot Insights and Sightings Map")
    }

    // MARK: - Top Scope Header

    private func headerStrip(snapshot: ShootInsightsSnapshot) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Text(state.groupFilter == .favorites ? "Favorites Insights" : "Shoot Insights")
                .font(.headline.weight(.semibold))
                .foregroundStyle(.primary)

            Text("\(snapshot.totalGroups) \(snapshot.totalGroups == 1 ? "Group" : "Groups") · \(snapshot.totalPhotos) \(snapshot.totalPhotos == 1 ? "Photo" : "Photos")")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)

            if state.isViewingSubsetOfLibrary {
                Button {
                    state.showWholeLibrary()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                        Text("Scope: \(state.activeScopeSummary) · Show Whole Library")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.accentColor.opacity(0.45), lineWidth: 0.85)
                    )
                }
                .buttonStyle(.plain)
                .help("Reset filters and switch to the whole library")
                .accessibilityLabel("Scope: \(state.activeScopeSummary). Show Whole Library")
            }

            Spacer()

            Text("Click any pin or bar to filter Gallery")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
    }

    // MARK: - Sightings Map (Auto-Collapses When Zero Valid Geotags)

    private func sightingsMapCard(
        snapshot: ShootInsightsSnapshot,
        assetsByID: [String: PhotoAsset]
    ) -> some View {
        let currentMapSignature = mapSignature(for: snapshot.mapClusters)
        return VStack(alignment: .leading, spacing: 8) {
            Map(
                position: Binding(
                    get: { interaction.mapCameraPosition },
                    set: { interaction.mapCameraPosition = $0 }
                )
            ) {
                ForEach(snapshot.mapClusters) { cluster in
                    let coordinate = CLLocationCoordinate2D(
                        latitude: cluster.latitude,
                        longitude: cluster.longitude
                    )
                    let repAsset = assetsByID[cluster.representativeAssetID]
                    let thumb = state.thumbnails[cluster.representativeAssetID]

                    Annotation("", coordinate: coordinate, anchor: .bottom) {
                        SightingMapPinView(
                            cluster: cluster,
                            thumbnail: thumb,
                            isHovered: interaction.hoveredClusterID == cluster.id
                        ) {
                            state.applyInsightsDrilldown(
                                title: mapDrilldownTitle(for: cluster),
                                matchingGroupIDs: Set(cluster.groupIDs)
                            )
                        }
                        .onAppear {
                            if let repAsset {
                                state.requestThumbnailIfNeeded(for: repAsset)
                            }
                        }
                        .onHover { hovering in
                            if hovering {
                                interaction.hoveredClusterID = cluster.id
                            } else if interaction.hoveredClusterID == cluster.id {
                                interaction.hoveredClusterID = nil
                            }
                        }
                    }
                    .annotationTitles(.hidden)
                }
            }
            .onChange(of: currentMapSignature) { _, _ in
                interaction.mapCameraPosition = .automatic
            }
            .mapStyle(.standard(elevation: .realistic))
            .frame(height: 368)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.75)
            )
            .accessibilityLabel(
                "Sightings Map with \(snapshot.mapClusters.count) \(snapshot.mapClusters.count == 1 ? "location cluster" : "location clusters")"
            )

            if snapshot.staleGPSExcludedCount > 0 {
                HStack(spacing: 6) {
                    Image(systemName: "location.slash")
                        .font(.caption2)
                    Text(staleGPSFootnote(count: snapshot.staleGPSExcludedCount))
                        .font(.caption)
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)
            }
        }
    }

    private func collapsedNoGPSNotice(staleExcludedCount: Int) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "location.slash")
                .font(.caption)
                .foregroundStyle(.secondary)

            Text("No GPS coordinates recorded in this shoot")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            if staleExcludedCount > 0 {
                Text("· \(staleGPSFootnote(count: staleExcludedCount))")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }

            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.white.opacity(0.04))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.75)
        )
        .accessibilityElement(children: .combine)
    }

    // MARK: - Responsive 3-Card Analytics Grid

    private func analyticsCardGrid(snapshot: ShootInsightsSnapshot) -> some View {
        let columns = [
            GridItem(.adaptive(minimum: 270, maximum: 540), spacing: 14, alignment: .top)
        ]

        return LazyVGrid(columns: columns, alignment: .leading, spacing: 14) {
            wildlifeSightingsCard(snapshot: snapshot)
            focalLengthReachCard(bins: snapshot.focalLengthBins)
            cameraAndLensCard(bins: snapshot.gearBins)
        }
    }

    // MARK: - Card 1: Wildlife Sightings (Species | Families Toggle + Scan Trigger)

    private func wildlifeSightingsCard(snapshot: ShootInsightsSnapshot) -> some View {
        let isFamilies = interaction.showFamiliesMode
        let bins = isFamilies ? snapshot.familyBins : snapshot.speciesBins

        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: isFamilies ? "pawprint" : "bird")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)

                Text("Wildlife Sightings")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                Picker(
                    "Taxon Level",
                    selection: Binding(
                        get: { interaction.showFamiliesMode },
                        set: { interaction.showFamiliesMode = $0 }
                    )
                ) {
                    Text("Species").tag(false)
                    Text("Families").tag(true)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.mini)
                .frame(width: 128)
                .accessibilityLabel("Wildlife distribution grouping")

                if state.isScanningWildlife {
                    Button("Stop") {
                        state.cancelWildlifeScan()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .help("Stop wildlife identification")
                } else if state.unscannedWildlifeGroupCount > 0 {
                    Button("Identify (\(state.unscannedWildlifeGroupCount))") {
                        state.scanUnscannedWildlife(automaticBackground: false)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .help("Identify wildlife species and families across \(state.unscannedWildlifeGroupCount) unscanned groups")
                } else if snapshot.totalGroups > 0 {
                    Button("Re-scan") {
                        state.rescanAllWildlife()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .help("Re-run wildlife species and family identification on groups in view")
                }
            }

            if state.isScanningWildlife {
                VStack(alignment: .leading, spacing: 5) {
                    ProgressView(value: state.wildlifeScanProgressFraction)
                        .progressViewStyle(.linear)

                    HStack(spacing: 6) {
                        Text(
                            state.wildlifeScanCompletedCount == 0
                                ? "Starting Neural Engine…"
                                : "\(state.wildlifeScanCompletedCount) of \(state.wildlifeScanTotalCount) groups analyzed"
                        )
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                        Spacer(minLength: 4)

                        Text(state.formattedWildlifeScanETA ?? "Calculating…")
                            .font(.caption2.monospacedDigit().weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.white.opacity(0.04))
                )
            }

            if bins.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(isFamilies ? "No wildlife families identified yet." : "No wildlife species identified yet.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Text("Click Identify above or run Species ID in Loupe to classify wildlife sightings (1 burst = 1 sighting).")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 10)
            } else {
                let maxSightings = max(1, bins.map(\.sightingGroupCount).max() ?? 1)
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(bins.prefix(8)) { bin in
                        let ratio = Double(bin.sightingGroupCount) / Double(maxSightings)
                        let tint = taxonTintColor(for: bin.taxonomicGroup)
                        let isHovered = interaction.hoveredSpeciesID == bin.id
                        let drillTitle = isFamilies ? "Family: \(bin.label)" : bin.label

                        Button {
                            state.applyInsightsDrilldown(
                                title: drillTitle,
                                matchingGroupIDs: bin.matchingGroupIDs
                            )
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(alignment: .firstTextBaseline, spacing: 6) {
                                    Text(bin.label)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)

                                    if let scientific = bin.scientificName,
                                       !scientific.isEmpty,
                                       scientific != bin.label {
                                        Text(scientific)
                                            .font(.caption2.italic())
                                            .foregroundStyle(.tertiary)
                                            .lineLimit(1)
                                    }

                                    Spacer(minLength: 6)

                                    Text("\(bin.sightingGroupCount)")
                                        .font(.caption.monospacedDigit().weight(.semibold))
                                        .foregroundStyle(.secondary)
                                }

                                ProportionalBarTrack(fraction: ratio, tint: tint, isHighlighted: isHovered)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(isHovered ? Color.white.opacity(0.07) : Color.clear)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("\(bin.label): \(bin.sightingGroupCount) \(bin.sightingGroupCount == 1 ? "sighting" : "sightings") (\(bin.totalFrameCount) frames). Click to filter Gallery.")
                        .onHover { hovering in
                            if hovering {
                                interaction.hoveredSpeciesID = bin.id
                            } else if interaction.hoveredSpeciesID == bin.id {
                                interaction.hoveredSpeciesID = nil
                            }
                        }
                        .accessibilityLabel(bin.label)
                        .accessibilityValue("\(bin.sightingGroupCount) \(bin.sightingGroupCount == 1 ? "sighting" : "sightings"), \(bin.totalFrameCount) frames")
                        .accessibilityHint("Click to filter Gallery to \(bin.label)")
                    }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, minHeight: 220, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.white.opacity(0.045))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.75)
        )
    }

    // MARK: - Card 2: Focal Length Reach (Native SwiftCharts BarMark)

    private func focalLengthReachCard(bins: [FocalLengthBin]) -> some View {
        let subtitle = state.isIndexingOpticalMetadata
            ? "Indexing EXIF \(state.opticalMetadataIndexedCount)/\(state.opticalMetadataTotalCount)…"
            : "Photos by optical range"
        return InsightsCardContainer(
            title: "Focal Length Reach",
            subtitle: subtitle,
            systemImage: "camera.aperture"
        ) {
            if bins.isEmpty {
                Text(
                    state.isIndexingOpticalMetadata
                        ? "Reading optical EXIF headers across your gallery…"
                        : "No focal length EXIF metadata recorded in this shoot."
                )
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .padding(.vertical, 10)
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    Chart(bins) { bin in
                        let shortLabel = shortFocalLabel(bin.label)
                        let isHovered = interaction.hoveredFocalID == bin.id

                        BarMark(
                            x: .value("Focal Range", shortLabel),
                            y: .value("Photos", bin.photoCount)
                        )
                        .foregroundStyle(
                            isHovered ? Color.accentColor : Color.accentColor.opacity(0.78)
                        )
                        .cornerRadius(4)
                    }
                    .chartXAxis {
                        AxisMarks { _ in
                            AxisValueLabel()
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .chartYAxis {
                        AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { _ in
                            AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [3, 3]))
                                .foregroundStyle(Color.white.opacity(0.10))
                            AxisValueLabel()
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .chartOverlay { proxy in
                        GeometryReader { geo in
                            Rectangle()
                                .fill(Color.clear)
                                .contentShape(Rectangle())
                                .onTapGesture { location in
                                    guard let plotFrame = proxy.plotFrame else { return }
                                    let origin = geo[plotFrame].origin
                                    let relativeX = location.x - origin.x
                                    if let tappedShortLabel = proxy.value(atX: relativeX, as: String.self),
                                       let matched = bins.first(where: { shortFocalLabel($0.label) == tappedShortLabel }) {
                                        state.applyInsightsDrilldown(
                                            title: matched.label,
                                            matchingGroupIDs: matched.matchingGroupIDs
                                        )
                                    }
                                }
                        }
                    }
                    .frame(height: 156)
                    .accessibilityLabel("Focal length distribution chart")

                    focalBinChipRow(bins: bins)
                }
            }
        }
    }

    private func focalBinChipRow(bins: [FocalLengthBin]) -> some View {
        let chipColumns = [GridItem(.adaptive(minimum: 84, maximum: 140), spacing: 6)]
        return LazyVGrid(columns: chipColumns, alignment: .leading, spacing: 6) {
            ForEach(bins) { bin in
                let isHovered = interaction.hoveredFocalID == bin.id
                Button {
                    state.applyInsightsDrilldown(
                        title: bin.label,
                        matchingGroupIDs: bin.matchingGroupIDs
                    )
                } label: {
                    HStack(spacing: 4) {
                        Text(shortFocalLabel(bin.label))
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Spacer(minLength: 2)
                        Text("\(bin.photoCount)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        Capsule()
                            .fill(isHovered ? Color.accentColor.opacity(0.24) : Color.white.opacity(0.06))
                    )
                    .overlay(
                        Capsule()
                            .strokeBorder(
                                isHovered ? Color.accentColor.opacity(0.55) : Color.white.opacity(0.09),
                                lineWidth: 0.75
                            )
                    )
                }
                .buttonStyle(.plain)
                .help("\(bin.label): \(bin.photoCount) photos across \(bin.groupCount) \(bin.groupCount == 1 ? "group" : "groups"). Click to filter Gallery.")
                .onHover { hovering in
                    if hovering {
                        interaction.hoveredFocalID = bin.id
                    } else if interaction.hoveredFocalID == bin.id {
                        interaction.hoveredFocalID = nil
                    }
                }
                .accessibilityLabel(bin.label)
                .accessibilityValue("\(bin.photoCount) photos in \(bin.groupCount) \(bin.groupCount == 1 ? "group" : "groups")")
                .accessibilityHint("Click to filter Gallery to \(bin.label)")
            }
        }
    }

    // MARK: - Card 3: Camera & Lens Breakdown

    private func cameraAndLensCard(bins: [GearUsageBin]) -> some View {
        let subtitle = state.isIndexingOpticalMetadata
            ? "Indexing EXIF \(state.opticalMetadataIndexedCount)/\(state.opticalMetadataTotalCount)…"
            : "Share of shoot"
        return InsightsCardContainer(
            title: "Camera & Lens",
            subtitle: subtitle,
            systemImage: "camera"
        ) {
            if bins.isEmpty {
                Text(
                    state.isIndexingOpticalMetadata
                        ? "Reading camera & lens EXIF across your gallery…"
                        : "No camera body or lens metadata recorded in this shoot."
                )
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .padding(.vertical, 10)
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(bins.prefix(8)) { bin in
                        let pct = Int((bin.shareFraction * 100.0).rounded())
                        let isHovered = interaction.hoveredGearID == bin.id

                        Button {
                            state.applyInsightsDrilldown(
                                title: bin.label,
                                matchingGroupIDs: bin.matchingGroupIDs
                            )
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(alignment: .firstTextBaseline, spacing: 6) {
                                    Text(bin.label)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                        .truncationMode(.tail)

                                    Spacer(minLength: 6)

                                    Text("\(pct)%")
                                        .font(.caption.monospacedDigit().weight(.semibold))
                                        .foregroundStyle(.secondary)

                                    Text("(\(bin.photoCount))")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.tertiary)
                                }

                                ProportionalBarTrack(
                                    fraction: bin.shareFraction,
                                    tint: Color.secondary.opacity(0.85),
                                    isHighlighted: isHovered
                                )
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(isHovered ? Color.white.opacity(0.07) : Color.clear)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("\(bin.label): \(bin.photoCount) photos (\(pct)%). Click to filter Gallery.")
                        .onHover { hovering in
                            if hovering {
                                interaction.hoveredGearID = bin.id
                            } else if interaction.hoveredGearID == bin.id {
                                interaction.hoveredGearID = nil
                            }
                        }
                        .accessibilityLabel(bin.label)
                        .accessibilityValue("\(pct) percent, \(bin.photoCount) photos")
                        .accessibilityHint("Click to filter Gallery to \(bin.label)")
                    }
                }
            }
        }
    }

    // MARK: - Empty Shoot Placeholder & Formatting Helpers

    private var emptyShootPlaceholder: some View {
        ContentUnavailableView {
            Label("No Shoot Loaded", systemImage: "chart.bar.xaxis")
        } description: {
            Text("Open a RAW shoot folder or Apple Photos album to explore sightings, focal reach, and gear insights.")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func mapDrilldownTitle(for cluster: SightingMapCluster) -> String {
        if let species = cluster.primarySpeciesName, !species.isEmpty {
            return species
        }
        return cluster.sightingCount == 1
            ? "Map Sighting"
            : "Map Cluster (\(cluster.sightingCount) Groups)"
    }

    private func staleGPSFootnote(count: Int) -> String {
        "Excluded \(count) \(count == 1 ? "group" : "groups") with stale (>24h) GPS fixes"
    }

    private func shortFocalLabel(_ fullLabel: String) -> String {
        fullLabel.replacingOccurrences(of: " mm", with: "")
    }

    private func mapSignature(for clusters: [SightingMapCluster]) -> String {
        clusters
            .map { "\($0.id):\($0.sightingCount)" }
            .joined(separator: "|")
    }
}

/// Shared dark-neutral HIG card container for the three actionable `ShootInsightsView` analytics panels.
private struct InsightsCardContainer<Content: View>: View {
    let title: String
    let subtitle: String
    let systemImage: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Image(systemName: systemImage)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)

                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)

                Spacer(minLength: 4)

                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }

            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, minHeight: 220, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.white.opacity(0.045))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.75)
        )
    }
}

/// Slim proportional horizontal bar used by the Wildlife Sightings and Camera & Lens breakdown rows.
private struct ProportionalBarTrack: View {
    let fraction: Double
    let tint: Color
    let isHighlighted: Bool

    var body: some View {
        GeometryReader { geo in
            let clamped = max(0.04, min(1.0, fraction))
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.white.opacity(0.08))

                Capsule()
                    .fill(isHighlighted ? Color.accentColor : tint.opacity(0.82))
                    .frame(width: max(6, geo.size.width * clamped))
            }
        }
        .frame(height: 6)
    }
}

/// Apple Photos *Places*-style circular thumbnail map annotation pin with sighting count / taxon badge.
private struct SightingMapPinView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let cluster: SightingMapCluster
    let thumbnail: CGImage?
    let isHovered: Bool
    let onSelect: () -> Void

    var body: some View {
        let ringColor = taxonTintColor(for: cluster.primaryTaxonGroup)

        Button(action: onSelect) {
            VStack(spacing: 3) {
                ZStack(alignment: .topTrailing) {
                    Group {
                        if let thumbnail {
                            Image(decorative: thumbnail, scale: 1.0)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                        } else {
                            ZStack {
                                Color(red: 0.18, green: 0.18, blue: 0.20)
                                Image(systemName: "camera.fill")
                                    .font(.system(size: 16))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .frame(width: 44, height: 44)
                    .clipShape(Circle())
                    .overlay(
                        Circle()
                            .strokeBorder(isHovered ? Color.accentColor : ringColor, lineWidth: 2.5)
                    )
                    .shadow(color: .black.opacity(0.45), radius: 6, y: 3)

                    if cluster.sightingCount > 1 || cluster.primaryTaxonGroup != nil {
                        Text("\(cluster.sightingCount)")
                            .font(.system(size: 10, weight: .bold, design: .rounded).monospacedDigit())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(
                                Capsule()
                                    .fill(cluster.primaryTaxonGroup != nil ? ringColor : Color.accentColor)
                            )
                            .overlay(
                                Capsule()
                                    .strokeBorder(Color.black.opacity(0.45), lineWidth: 0.75)
                            )
                            .offset(x: 6, y: -4)
                    }
                }

                if let species = cluster.primarySpeciesName, !species.isEmpty {
                    Text(species)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(
                            Capsule()
                                .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5)
                        )
                }
            }
            .scaleEffect(isHovered ? 1.07 : 1.0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: isHovered)
        }
        .buttonStyle(.plain)
        .help(pinTooltip)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(pinAccessibilityLabel)
        .accessibilityHint("Click to filter Gallery to sightings at this location")
    }

    private var pinTooltip: String {
        let countText = "\(cluster.sightingCount) \(cluster.sightingCount == 1 ? "sighting" : "sightings")"
        if let species = cluster.primarySpeciesName, !species.isEmpty {
            return "\(species) · \(countText). Click to filter Gallery."
        }
        return "\(countText) at this location. Click to filter Gallery."
    }

    private var pinAccessibilityLabel: String {
        let countText = "\(cluster.sightingCount) \(cluster.sightingCount == 1 ? "sighting" : "sightings")"
        if let species = cluster.primarySpeciesName, !species.isEmpty {
            return "\(species), \(countText)"
        }
        return "Map location, \(countText)"
    }
}

/// Maps an optional wildlife taxonomic group string to a calm accent color for pins and species bars.
///
/// Args:
///   taxonomicGroup: Broad wildlife taxon label (e.g., `"Birds"`, `"Mammals"`, `"Insects"`).
///
/// Returns:
///   A muted semantic `Color` distinguishing taxonomic groups without visual clutter.
private func taxonTintColor(for taxonomicGroup: String?) -> Color {
    guard let normalized = taxonomicGroup?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
          !normalized.isEmpty else {
        return Color.white.opacity(0.88)
    }
    if normalized.contains("bird") || normalized.contains("aves") {
        return .cyan
    }
    if normalized.contains("mammal") {
        return .orange
    }
    if normalized.contains("insect") || normalized.contains("butterfly") || normalized.contains("arachnid") {
        return .yellow
    }
    if normalized.contains("reptile") || normalized.contains("amphib") {
        return .teal
    }
    if normalized.contains("plant") || normalized.contains("flora") || normalized.contains("fungi") {
        return .green
    }
    return .accentColor
}
