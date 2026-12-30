import AppKit
import CoreGraphics
import KestrelCore
import SwiftUI

/// Transient pointer-interaction and gesture state for `GroupGalleryGridView`.
///
/// Held as a reference-typed `@Observable` model so hover-skimming and trackpad pinch-to-resize
/// update smoothly without relying on `@State`.
@MainActor
@Observable
private final class GalleryInteractionModel {
    var hoveredGroupID: String?
    var skimmedFrameIndex: Int = 0
    var pinchStartTileSize: Double?

    /// Updates the hovered group and target skim frame index from a normalized horizontal pointer ratio.
    ///
    /// Args:
    ///   groupID: Identifier of the `PhotoGroup` currently under the pointer.
    ///   normalizedX: Horizontal pointer position normalized to `0.0...1.0`.
    ///   frameCount: Total number of frames in the group.
    ///
    /// Returns:
    ///   The resolved zero-based frame index clamped to `0 ..< max(frameCount, 1)`.
    @discardableResult
    func updateSkim(groupID: String, normalizedX: CGFloat, frameCount: Int) -> Int {
        guard frameCount > 1 else {
            hoveredGroupID = groupID
            skimmedFrameIndex = 0
            return 0
        }
        let clampedFraction = max(0.0, min(0.9999, Double(normalizedX)))
        let index = min(frameCount - 1, max(0, Int(clampedFraction * Double(frameCount))))
        if hoveredGroupID != groupID {
            hoveredGroupID = groupID
        }
        if skimmedFrameIndex != index {
            skimmedFrameIndex = index
        }
        return index
    }

    /// Clears hover-skim state when the pointer leaves the given group tile.
    ///
    /// Args:
    ///   groupID: Identifier of the `PhotoGroup` the pointer exited.
    func endSkim(for groupID: String) {
        if hoveredGroupID == groupID {
            hoveredGroupID = nil
            skimmedFrameIndex = 0
        }
    }
}

/// Zoomed-out, group-first photography grid (`G` / `⌘1`) rendering one calm tile per `PhotoGroup`.
///
/// Implements the audited Apple Photos / Pixelmator Pro minimalist contract:
/// - Singles appear as clean rounded thumbnails with zero type-badge or EXIF text clutter.
/// - Multi-frame groups (`Burst`, `Focus Stack`, `Panorama`) show a subtle 2-layer stacked-card top edge
///   and a single `.ultraThinMaterial` top-left type+count capsule (tinted subtly when a merged master exists).
/// - Horizontal hover-skimming previews member frames in place without leaving the grid.
/// - Trackpad pinch (`MagnifyGesture`) and a quiet bottom-right floating HUD control grid density and aspect mode.
public struct GroupGalleryGridView: View {
    private static let tileSizeRange: ClosedRange<Double> = 130...340
    private static let surfaceColor = Color(red: 0.118, green: 0.118, blue: 0.125)

    @Bindable var state: KestrelAppState
    private let interaction = GalleryInteractionModel()

    /// Creates the group-first gallery grid view.
    ///
    /// Args:
    ///   state: Shared `@MainActor` `KestrelAppState` coordinator.
    public init(state: KestrelAppState) {
        self.state = state
    }

    public var body: some View {
        let visibleGroups = state.filteredGroups

        ZStack(alignment: .bottomTrailing) {
            Self.surfaceColor

            VStack(spacing: 0) {
                if let drilldown = state.insightsDrilldownFilter {
                    drilldownFilterBar(drilldown, matchCount: visibleGroups.count)
                }

                if state.isLoadingSource && state.groups.isEmpty {
                    loadingPlaceholder
                } else if state.groups.isEmpty {
                    emptyShootPlaceholder
                } else if visibleGroups.isEmpty {
                    emptyFilteredPlaceholder
                } else {
                    galleryScrollGrid(groups: visibleGroups)
                }
            }

            if !visibleGroups.isEmpty {
                HStack(spacing: 10) {
                    if state.isScanningWildlife {
                        HStack(spacing: 7) {
                            ProgressView()
                                .controlSize(.small)
                            Text(
                                state.wildlifeScanCompletedCount == 0
                                    ? "Preparing Neural Engine…"
                                    : "Identifying Wildlife · \(state.wildlifeScanCompletedCount)/\(state.wildlifeScanTotalCount)"
                            )
                            .font(.caption.monospacedDigit().weight(.medium))
                            Button("Stop") {
                                state.cancelWildlifeScan()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(
                            Capsule()
                                .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75)
                        )
                    }

                    floatingDensityHUD
                }
                .padding(.trailing, 16)
                .padding(.bottom, 16)
            }
        }
        .environment(\.colorScheme, .dark)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .gesture(pinchResizeGesture)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Group Gallery Grid")
    }

    // MARK: - Active Drill-Down Chip Bar

    private func drilldownFilterBar(_ filter: InsightsDrilldownFilter, matchCount: Int) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "line.3.horizontal.decrease.circle.fill")
                    .font(.caption)
                    .foregroundStyle(Color.accentColor)

                Text("Filtered: \(filter.title)")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Text("· \(matchCount)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)

                Button {
                    state.clearInsightsDrilldown()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Clear Insights filter")
                .accessibilityLabel("Clear filter \(filter.title)")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.75)
            )

            Spacer()
        }
        .padding(.horizontal, 18)
        .padding(.top, 12)
        .padding(.bottom, 4)
    }

    // MARK: - Adaptive Lazy Grid

    private func galleryScrollGrid(
        groups: [PhotoGroup]
    ) -> some View {
        let minWidth = max(Self.tileSizeRange.lowerBound, min(Self.tileSizeRange.upperBound, state.galleryTileSize))
        let columns = [
            GridItem(.adaptive(minimum: minWidth, maximum: minWidth * 1.35), spacing: 14)
        ]

        return ScrollViewReader { proxy in
            ScrollView(.vertical) {
                LazyVGrid(columns: columns, alignment: .leading, spacing: 16) {
                    ForEach(groups) { group in
                        let members = group.assetIDs.compactMap { state.asset(forID: $0) }
                        let hasMergedMaster =
                            (group.kind == .focusBracket && state.focusStackResults[group.id] != nil) ||
                            (group.kind == .panorama && state.panoramaResults[group.id] != nil)

                        GroupGalleryTile(
                            state: state,
                            interaction: interaction,
                            group: group,
                            memberAssets: members,
                            isSelected: state.selectedGroupID == group.id,
                            hasMergedMaster: hasMergedMaster,
                            isSquareAspect: state.gallerySquareAspect
                        )
                        .id(group.id)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 14)
                .padding(.bottom, 72)
                .background(
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture {
                            state.selectedGroupID = nil
                        }
                )
            }
            .background(
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture {
                        state.selectedGroupID = nil
                    }
            )
            .onChange(of: state.selectedGroupID) { _, newGroupID in
                if let newGroupID {
                    var tx = Transaction()
                    tx.disablesAnimations = true
                    tx.animation = nil
                    withTransaction(tx) {
                        proxy.scrollTo(newGroupID)
                    }
                }
            }
            .onAppear {
                if let initialGroupID = state.selectedGroupID {
                    proxy.scrollTo(initialGroupID, anchor: .bottom)
                }
            }
        }
    }

    // MARK: - Floating Bottom-Right HUD & Pinch Gesture

    private var floatingDensityHUD: some View {
        HStack(spacing: 10) {
            Button {
                state.gallerySquareAspect.toggle()
            } label: {
                Image(systemName: state.gallerySquareAspect ? "aspectratio" : "square")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary)
                    .frame(width: 24, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(state.gallerySquareAspect ? "Switch to Aspect Ratio Grid" : "Switch to Square Grid")
            .accessibilityLabel("Grid Aspect Mode")
            .accessibilityValue(state.gallerySquareAspect ? "Square" : "Original Aspect Ratio")

            Divider()
                .frame(height: 14)

            Image(systemName: "photo")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            Slider(value: $state.galleryTileSize, in: Self.tileSizeRange)
                .controlSize(.mini)
                .frame(width: 96)
                .help("Adjust gallery tile size (or pinch on trackpad)")
                .accessibilityLabel("Gallery Tile Size")
                .accessibilityValue("\(Int(state.galleryTileSize.rounded())) points")

            Image(systemName: "photo")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.75)
        )
        .shadow(color: .black.opacity(0.32), radius: 10, y: 4)
    }

    private var pinchResizeGesture: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                let base = interaction.pinchStartTileSize ?? state.galleryTileSize
                if interaction.pinchStartTileSize == nil {
                    interaction.pinchStartTileSize = base
                }
                let scaled = base * Double(value.magnification)
                state.galleryTileSize = min(
                    Self.tileSizeRange.upperBound,
                    max(Self.tileSizeRange.lowerBound, scaled)
                )
            }
            .onEnded { _ in
                interaction.pinchStartTileSize = nil
            }
    }

    // MARK: - Calm Empty & Loading States

    private var loadingPlaceholder: some View {
        VStack {
            Spacer()
            ProgressView()
                .controlSize(.regular)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyShootPlaceholder: some View {
        ContentUnavailableView {
            Label("Open a Shoot to Begin", systemImage: "square.grid.3x3")
        } description: {
            Text("Drop a RAW shoot folder onto this window, or connect your Apple Photos library.")
        } actions: {
            HStack(spacing: 12) {
                Button("Open Shoot Folder…") {
                    state.promptOpenFolder()
                }
                .buttonStyle(.borderedProminent)

                if !state.photosAccess.canRead {
                    Button("Connect Apple Photos") {
                        Task { await state.connectPhotosLibrary() }
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyFilteredPlaceholder: some View {
        ContentUnavailableView {
            Label("No Matching Groups", systemImage: "line.3.horizontal.decrease.circle")
        } description: {
            Text("No photo groups match the active filter.")
        } actions: {
            HStack(spacing: 10) {
                Button("Clear All Filters") {
                    state.clearAllFilters()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Individual group card inside `GroupGalleryGridView` supporting 2-layer stack depth, hover-skimming,
/// quiet keeper/reject indicators, and full VoiceOver semantics.
private struct GroupGalleryTile: View {
    @Bindable var state: KestrelAppState
    let interaction: GalleryInteractionModel
    let group: PhotoGroup
    let memberAssets: [PhotoAsset]
    let isSelected: Bool
    let hasMergedMaster: Bool
    let isSquareAspect: Bool

    var body: some View {
        let isMultiFrame = group.count > 1
        let isHovered = interaction.hoveredGroupID == group.id
        let primaryAsset = resolvedPrimaryAsset
        let displayedAsset = resolvedDisplayedAsset(isHovered: isHovered, fallback: primaryAsset)
        let displayedThumbnail = displayedAsset.flatMap { state.thumbnails[$0.id] }
            ?? primaryAsset.flatMap { state.thumbnails[$0.id] }
        let hasPickedKeeper = memberAssets.contains { $0.pickState == .picked }
        let hasFavorite = memberAssets.contains { $0.isFavorite }
        let isAllRejected = !memberAssets.isEmpty && memberAssets.allSatisfy { $0.pickState == .rejected }

        VStack(spacing: 0) {
            ZStack(alignment: .top) {
                if isMultiFrame {
                    stackedCardBackdrop
                }

                Color.clear
                    .aspectRatio(isSquareAspect ? 1.0 : 4.0 / 3.0, contentMode: .fit)
                    .overlay {
                        GeometryReader { geo in
                            tileCardSurface(
                                size: geo.size,
                                thumbnail: displayedThumbnail,
                                isMultiFrame: isMultiFrame,
                                isHovered: isHovered,
                                hasPickedKeeper: hasPickedKeeper,
                                hasFavorite: hasFavorite
                            )
                            .onContinuousHover(coordinateSpace: .local) { phase in
                                handleHover(phase: phase, width: geo.size.width)
                            }
                        }
                    }
                    .padding(.top, 8)
            }
            .opacity(isAllRejected ? 0.35 : 1.0)
        }
        .contentShape(Rectangle())
        .onTapGesture(count: 1) {
            state.selectGroup(group)
        }
        .simultaneousGesture(
            TapGesture(count: 2).onEnded {
                state.selectGroup(group)
                state.workspaceMode = .loupe
            }
        )
        .contextMenu {
            if let primaryAsset {
                Button {
                    state.toggleFavorite(forAssetID: primaryAsset.id)
                } label: {
                    Label(
                        primaryAsset.isFavorite ? "Unfavorite" : "Favorite",
                        systemImage: primaryAsset.isFavorite ? "heart.slash" : "heart"
                    )
                }
            }

            Button {
                state.identifyWildlife(inGroup: group)
            } label: {
                Label("Identify Wildlife", systemImage: "bird")
            }

            Divider()

            Button(role: .destructive) {
                Task {
                    _ = await state.deleteAssets(ids: group.assetIDs)
                }
            } label: {
                Label(
                    group.count > 1 ? "Delete Group (\(group.count) Photos)…" : "Delete…",
                    systemImage: "trash"
                )
            }
        }
        .onAppear {
            if let primaryAsset {
                state.requestThumbnailIfNeeded(for: primaryAsset)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabelText(primaryAsset: primaryAsset))
        .accessibilityValue(
            accessibilityValueText(
                hasPickedKeeper: hasPickedKeeper,
                isAllRejected: isAllRejected
            )
        )
        .accessibilityHint("Click to select, double-click or press Return to open in Loupe")
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
        .accessibilityAction(named: "Open in Loupe") {
            state.selectGroup(group)
            state.workspaceMode = .loupe
        }
    }

    // MARK: - Stacked Card Visuals & Badges

    private var stackedCardBackdrop: some View {
        ZStack(alignment: .top) {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.white.opacity(0.09))
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.75)
                )
                .frame(height: 16)
                .padding(.horizontal, 16)
                .offset(y: 0)

            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.white.opacity(0.15))
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.75)
                )
                .frame(height: 16)
                .padding(.horizontal, 8)
                .offset(y: 4)
        }
        .allowsHitTesting(false)
    }

    private func tileCardSurface(
        size: CGSize,
        thumbnail: CGImage?,
        isMultiFrame: Bool,
        isHovered: Bool,
        hasPickedKeeper: Bool,
        hasFavorite: Bool
    ) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.white.opacity(0.045))

            if let thumbnail {
                if isSquareAspect {
                    Image(decorative: thumbnail, scale: 1.0)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: size.width, height: size.height)
                        .clipped()
                } else {
                    Image(decorative: thumbnail, scale: 1.0)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: size.width, height: size.height)
                }
            } else {
                Image(systemName: group.kind.systemImage)
                    .font(.system(size: 20, weight: .light))
                    .foregroundStyle(.secondary.opacity(0.55))
            }

            // Top-left single badge ONLY for multi-frame groups (zero badge confetti on Singles).
            if isMultiFrame {
                VStack {
                    HStack {
                        multiFrameCapsule
                        Spacer(minLength: 0)
                    }
                    Spacer(minLength: 0)
                }
                .padding(8)
            }

            // Bottom indicators: subtle pink heart on bottom-left when favorited; quiet green keeper dot on bottom-right.
            if hasFavorite || hasPickedKeeper {
                VStack {
                    Spacer(minLength: 0)
                    HStack {
                        if hasFavorite {
                            Image(systemName: "heart.fill")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.pink)
                                .padding(3.5)
                                .background(Circle().fill(Color.black.opacity(0.68)))
                        }
                        Spacer(minLength: 0)
                        if hasPickedKeeper {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(.green)
                                .background(Circle().fill(Color.black.opacity(0.72)).padding(1))
                        }
                    }
                }
                .padding(8)
            }

            // Subtle hover-skim scrub bar along the bottom edge while actively skimming a stack.
            if isMultiFrame && isHovered && memberAssets.count > 1 {
                VStack {
                    Spacer(minLength: 0)
                    skimProgressBar(totalWidth: max(1, size.width - 16))
                        .padding(.horizontal, 8)
                        .padding(.bottom, 5)
                }
                .allowsHitTesting(false)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(borderColor(isHovered: isHovered), lineWidth: isSelected ? 2.5 : 1.0)
        )
        .shadow(color: .black.opacity(isSelected ? 0.40 : 0.22), radius: isSelected ? 8 : 4, y: 2)
    }

    private var multiFrameCapsule: some View {
        HStack(spacing: 4) {
            Image(systemName: group.kind.systemImage)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(hasMergedMaster ? Color.accentColor : Color.primary)

            Text("\(group.count)")
                .font(.caption2.monospacedDigit().weight(.semibold))
                .foregroundStyle(.primary)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3.5)
        .background {
            Capsule()
                .fill(.ultraThinMaterial)
                .overlay {
                    if hasMergedMaster {
                        Capsule()
                            .fill(Color.accentColor.opacity(0.24))
                    }
                }
        }
        .overlay(
            Capsule()
                .strokeBorder(
                    hasMergedMaster ? Color.accentColor.opacity(0.55) : Color.white.opacity(0.14),
                    lineWidth: 0.75
                )
        )
    }

    private func skimProgressBar(totalWidth: CGFloat) -> some View {
        let count = max(1, memberAssets.count)
        let currentIndex = min(count - 1, max(0, interaction.skimmedFrameIndex))
        let progress = count > 1 ? CGFloat(currentIndex + 1) / CGFloat(count) : 1.0

        return ZStack(alignment: .leading) {
            Capsule()
                .fill(Color.white.opacity(0.22))
                .frame(height: 2.5)

            Capsule()
                .fill(Color.white.opacity(0.92))
                .frame(width: max(8, totalWidth * progress), height: 2.5)
        }
    }

    // MARK: - Resolution & Hover-Skimming Helpers

    private var resolvedPrimaryAsset: PhotoAsset? {
        if let primaryID = group.primaryAssetID,
           let match = memberAssets.first(where: { $0.id == primaryID }) {
            return match
        }
        return memberAssets.first
    }

    private func resolvedDisplayedAsset(isHovered: Bool, fallback: PhotoAsset?) -> PhotoAsset? {
        guard isHovered, memberAssets.count > 1 else {
            return fallback
        }
        let clamped = min(memberAssets.count - 1, max(0, interaction.skimmedFrameIndex))
        return memberAssets[clamped]
    }

    private func handleHover(phase: HoverPhase, width: CGFloat) {
        switch phase {
        case let .active(location):
            guard memberAssets.count > 1, width > 1 else {
                interaction.hoveredGroupID = group.id
                return
            }
            let normalizedX = location.x / width
            let targetIndex = interaction.updateSkim(
                groupID: group.id,
                normalizedX: normalizedX,
                frameCount: memberAssets.count
            )
            state.requestThumbnailIfNeeded(for: memberAssets[targetIndex])
            if targetIndex + 1 < memberAssets.count {
                state.requestThumbnailIfNeeded(for: memberAssets[targetIndex + 1])
            }
            if targetIndex > 0 {
                state.requestThumbnailIfNeeded(for: memberAssets[targetIndex - 1])
            }
        case .ended:
            interaction.endSkim(for: group.id)
        }
    }

    private func borderColor(isHovered: Bool) -> Color {
        if isSelected {
            return .accentColor
        }
        if isHovered {
            return Color.white.opacity(0.32)
        }
        return Color.white.opacity(0.09)
    }

    // MARK: - Accessibility Descriptions

    private func accessibilityLabelText(primaryAsset: PhotoAsset?) -> String {
        if group.count == 1 {
            let title = group.customTitle ?? primaryAsset?.filename ?? "Photo"
            return "\(title), Single photo"
        }
        var parts: [String] = ["\(group.kind.displayName), \(group.count) photos"]
        if let custom = group.customTitle, !custom.isEmpty {
            parts.insert(custom, at: 0)
        }
        if let species = resolvedGroupSpeciesLabel {
            parts.append(species)
        }
        return parts.joined(separator: ", ")
    }

    private func accessibilityValueText(hasPickedKeeper: Bool, isAllRejected: Bool) -> String {
        var parts: [String] = []
        if isAllRejected {
            parts.append("All frames rejected")
        } else if hasPickedKeeper {
            parts.append("Contains picked keepers")
        } else {
            parts.append("Unflagged")
        }
        if hasMergedMaster {
            parts.append("Merged master ready")
        }
        if let date = group.startDate {
            parts.append(date.formatted(date: .omitted, time: .shortened))
        }
        return parts.joined(separator: ", ")
    }

    private var resolvedGroupSpeciesLabel: String? {
        for member in memberAssets {
            if let pred = state.speciesPredictions[member.id]?.primary.commonName, !pred.isEmpty {
                return pred
            }
            if let label = member.speciesLabel, !label.isEmpty {
                return label
            }
        }
        return nil
    }
}
