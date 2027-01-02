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
/// Implements the audited Apple Photos / Pixelmator Pro minimalist contract per Apple's Human Interface
/// Guidelines (https://developer.apple.com/design/human-interface-guidelines):
/// - Singles appear as clean rounded thumbnails with zero type-badge or EXIF text clutter.
/// - Multi-frame groups (`Burst`, `Focus Stack`, `Panorama`) show a subtle 2-layer stacked-card top edge
///   and a single `.ultraThinMaterial` top-left type+count capsule (tinted subtly when a merged master exists).
/// - Standard macOS `⌘-Click` (non-contiguous toggle), `⇧-Click` / `⇧-Arrow` (contiguous range), and `⌘A`
///   multi-selection reveal top-right accent checkmarks and a quiet bottom-leading batch action pill only
///   while `> 1` groups are selected.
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
        let trimmedSearch = state.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)

        ZStack(alignment: .bottomTrailing) {
            Self.surfaceColor

            VStack(spacing: 0) {
                if !trimmedSearch.isEmpty {
                    searchFilterBar(query: trimmedSearch, matchCount: visibleGroups.count)
                }

                if let drilldown = state.insightsDrilldownFilter {
                    drilldownFilterBar(drilldown, matchCount: visibleGroups.count)
                }

                if state.isLoadingSource && state.groups.isEmpty {
                    loadingPlaceholder
                } else if state.groups.isEmpty {
                    emptyShootPlaceholder
                } else if visibleGroups.isEmpty {
                    emptyFilteredPlaceholder(trimmedSearch: trimmedSearch)
                } else {
                    galleryScrollGrid(groups: visibleGroups)
                }
            }

            if !visibleGroups.isEmpty {
                floatingDensityHUD
                    .padding(.trailing, 16)
                    .padding(.bottom, 16)
            }
        }
        .overlay(alignment: .bottomLeading) {
            if !visibleGroups.isEmpty && state.selectedGalleryGroupCount > 1 {
                floatingMultiSelectPill
                    .padding(.leading, 18)
                    .padding(.bottom, 16)
            }
        }
        .environment(\.colorScheme, .dark)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .gesture(pinchResizeGesture)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Group Gallery Grid")
    }

    // MARK: - Active Search & Drill-Down Filter Bars

    private func searchFilterBar(query: String, matchCount: Int) -> some View {
        let unscanned = state.unscannedWildlifeGroupCount
        let suggestWildlifeScan = PhotoSearchEngine.isBiologicalQuery(query)
            && unscanned > 0
            && !state.isScanningWildlife

        return HStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.accentColor)

                Text("Search: \"\(query)\" · \(matchCount) \(matchCount == 1 ? "Match" : "Matches")")
                    .font(.caption.monospacedDigit().weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Button {
                    state.searchQuery = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Clear search query")
                .accessibilityLabel("Clear search \(query)")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.75)
            )

            if suggestWildlifeScan {
                Button {
                    state.scanUnscannedWildlife(automaticBackground: false)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "sparkles")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                        Text("Identify \(unscanned) Unscanned \(unscanned == 1 ? "Group" : "Groups")")
                            .font(.caption.monospacedDigit().weight(.medium))
                            .foregroundStyle(.primary)
                    }
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.accentColor.opacity(0.45), lineWidth: 0.85)
                    )
                }
                .buttonStyle(.plain)
                .help("Run BioCLIP wildlife identification across remaining unscanned groups")
            }

            Spacer()
        }
        .padding(.horizontal, 18)
        .padding(.top, 12)
        .padding(.bottom, 4)
    }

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
                            state.focusStackResults[group.id] != nil ||
                            state.panoramaResults[group.id] != nil

                        GroupGalleryTile(
                            state: state,
                            interaction: interaction,
                            group: group,
                            memberAssets: members,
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
                            state.clearMultiSelection()
                        }
                )
            }
            .background {
                ZStack {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture {
                            state.selectedGroupID = nil
                            state.clearMultiSelection()
                        }
                    GallerySelectionScrollObserver(state: state, proxy: proxy)
                }
            }
            .onAppear {
                if let initialGroupID = state.selectedGroupID {
                    proxy.scrollTo(initialGroupID, anchor: .bottom)
                }
            }
        }
    }

    // MARK: - Floating Bottom-Leading Multi-Selection Pill & Bottom-Right Density HUD

    /// Whisper-quiet `.ultraThinMaterial` batch action pill mounted at the bottom-leading corner
    /// opposite `floatingDensityHUD` exclusively while multiple groups are selected (`> 1`), aligned with
    /// Apple's Human Interface Guidelines (https://developer.apple.com/design/human-interface-guidelines).
    private var floatingMultiSelectPill: some View {
        let selectedGroupCount = state.selectedGalleryGroupCount
        let photoCount = state.selectedGalleryPhotoAssetIDs.count

        return HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .accessibilityHidden(true)

                Text("\(selectedGroupCount) Selected · \(photoCount) \(photoCount == 1 ? "Photo" : "Photos")")
                    .font(.caption.monospacedDigit().weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }

            Divider()
                .frame(height: 14)

            Button(role: .destructive) {
                state.deleteSelectedPhotoOrGroup(confirmLocalTrash: state.confirmLocalTrashWithDialog)
            } label: {
                Label("Delete", systemImage: "trash")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("Move selected photos to Trash (⌫)")
            .accessibilityLabel("Delete \(photoCount) Selected \(photoCount == 1 ? "Photo" : "Photos")")

            Button {
                state.clearMultiSelection()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 20, height: 20)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help("Clear multi-selection (Esc)")
            .accessibilityLabel("Clear Multi-Selection")
        }
        .padding(.leading, 12)
        .padding(.trailing, 8)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.75)
        )
        .shadow(color: .black.opacity(0.32), radius: 10, y: 4)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Gallery Multi-Selection Actions")
    }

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

            Divider()
                .frame(height: 14)

            Button {
                state.toggleGallerySortOrder()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.up.arrow.down")
                        .font(.system(size: 10, weight: .semibold))
                        .accessibilityHidden(true)
                    Text(state.gallerySortOrder.rawValue)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .foregroundStyle(.primary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Switch Gallery order between Oldest First and Newest First")
            .accessibilityIdentifier("gallerySortOrderToggle")
            .accessibilityLabel("Gallery Sort Order")
            .accessibilityValue(state.gallerySortOrder.rawValue)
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

    private func emptyFilteredPlaceholder(trimmedSearch: String) -> some View {
        let unscanned = state.unscannedWildlifeGroupCount
        let suggestWildlifeScan = !trimmedSearch.isEmpty
            && PhotoSearchEngine.isBiologicalQuery(trimmedSearch)
            && unscanned > 0
            && !state.isScanningWildlife
        let chips = Array(state.searchSuggestionChips.prefix(5))

        return VStack(spacing: 16) {
            Spacer()

            Image(systemName: trimmedSearch.isEmpty ? "line.3.horizontal.decrease.circle" : "magnifyingglass")
                .font(.system(size: 40, weight: .regular))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)

            VStack(spacing: 6) {
                Text(trimmedSearch.isEmpty ? "No Matching Groups" : "No Matching Photos")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(.primary)

                Text(
                    !trimmedSearch.isEmpty
                        ? (suggestWildlifeScan
                            ? "No identified groups match \"\(trimmedSearch)\" yet. \(unscanned) \(unscanned == 1 ? "group has" : "groups have") not been scanned for wildlife species."
                            : "No photo groups match \"\(trimmedSearch)\".")
                        : "No photo groups match the active filter."
                )
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 460)
            }

            HStack(spacing: 10) {
                Button("Clear All Filters") {
                    state.clearAllFilters()
                }
                .buttonStyle(.borderedProminent)

                if suggestWildlifeScan {
                    Button("Identify \(unscanned) Unscanned \(unscanned == 1 ? "Group" : "Groups")") {
                        state.scanUnscannedWildlife(automaticBackground: false)
                    }
                    .buttonStyle(.bordered)
                }
            }
            .padding(.top, 2)

            if !chips.isEmpty {
                HStack(spacing: 8) {
                    ForEach(chips) { chip in
                        Button {
                            state.clearAllFilters()
                            state.searchQuery = chip.query
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: chip.systemImage)
                                    .font(.caption2)
                                Text(chip.title)
                                    .font(.caption.weight(.medium))
                                    .lineLimit(1)
                                Text("\(chip.matchCount)")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .background(Color.white.opacity(0.07), in: Capsule())
                            .overlay(
                                Capsule()
                                    .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.75)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.top, 2)
            }

            Spacer()
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Zero-size helper isolating `state.selectedGroupID` observation so arrow-key selection changes
/// scroll the active tile into view without re-evaluating `GroupGalleryGridView.body` or diffing `ForEach(groups)`.
private struct GallerySelectionScrollObserver: View {
    let state: KestrelAppState
    let proxy: ScrollViewProxy

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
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
    }
}

/// Individual group card inside `GroupGalleryGridView` supporting 2-layer stack depth, hover-skimming,
/// quiet favorite indicators, and full VoiceOver semantics.
private struct GroupGalleryTile: View {
    @Bindable var state: KestrelAppState
    let interaction: GalleryInteractionModel
    let group: PhotoGroup
    let memberAssets: [PhotoAsset]
    let hasMergedMaster: Bool
    let isSquareAspect: Bool

    var body: some View {
        let isSelected = state.isGroupSelected(group.id)
        let isMultiSelecting = state.selectedGalleryGroupCount > 1
        let isMultiFrame = group.count > 1
        let isHovered = interaction.hoveredGroupID == group.id
        let primaryAsset = resolvedPrimaryAsset
        let displayedAsset = resolvedDisplayedAsset(isHovered: isHovered, fallback: primaryAsset)
        let displayedThumbnail = displayedAsset.flatMap { state.thumbnails[$0.id] }
            ?? primaryAsset.flatMap { state.thumbnails[$0.id] }
        let hasFavorite = memberAssets.contains { $0.isFavorite }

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
                                isSelected: isSelected,
                                isMultiSelected: isMultiSelecting && isSelected,
                                isMultiFrame: isMultiFrame,
                                isHovered: isHovered,
                                hasFavorite: hasFavorite
                            )
                            .onContinuousHover(coordinateSpace: .local) { phase in
                                handleHover(phase: phase, width: geo.size.width)
                            }
                        }
                    }
                    .padding(.top, 8)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(count: 1) {
            state.releaseTextFocusForCanvasNavigation()
            let modifiers = NSEvent.modifierFlags.intersection([.command, .shift, .option, .control])
            state.handleGalleryGroupClick(group, modifiers: modifiers)
        }
        .simultaneousGesture(
            TapGesture(count: 2).onEnded {
                guard NSEvent.modifierFlags.intersection([.command, .shift]).isEmpty else { return }
                state.releaseTextFocusForCanvasNavigation()
                if hasMergedMaster {
                    state.jumpToMergedGroup(groupID: group.id, primaryAssetID: group.primaryAssetID)
                } else {
                    state.selectGroup(group)
                    state.workspaceMode = .loupe
                }
            }
        )
        .contextMenu {
            if state.isGroupSelected(group.id) && state.selectedGalleryGroupCount > 1 {
                let batchIDs = state.selectedGalleryPhotoAssetIDs
                let groupCount = state.selectedGalleryGroupCount

                Button {
                    state.combineSelectedGroups(as: nil)
                } label: {
                    Label("Combine \(groupCount) Groups", systemImage: "square.stack.3d.down.right")
                }

                Menu("Combine as") {
                    Button {
                        state.combineSelectedGroups(as: .burst)
                    } label: {
                        Label("Burst", systemImage: GroupKind.burst.systemImage)
                    }

                    Button {
                        state.combineSelectedGroups(as: .focusBracket)
                    } label: {
                        Label("Focus Stack", systemImage: GroupKind.focusBracket.systemImage)
                    }

                    Button {
                        state.combineSelectedGroups(as: .panorama)
                    } label: {
                        Label("Panorama", systemImage: GroupKind.panorama.systemImage)
                    }
                }

                Divider()

                Button {
                    state.clearMultiSelection()
                } label: {
                    Label("Deselect All", systemImage: "xmark.circle")
                }

                Divider()

                Button(role: .destructive) {
                    Task {
                        _ = await state.deleteAssets(
                            ids: batchIDs,
                            confirmLocalTrash: state.confirmLocalTrashWithDialog
                        )
                    }
                } label: {
                    Label(
                        "Delete \(batchIDs.count) Selected Photos (\(groupCount) Items)…",
                        systemImage: "trash"
                    )
                }
            } else {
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

                if group.count > 1 {
                    Divider()

                    if state.isManuallyCombinedGroup(group) {
                        Button {
                            state.splitCombinedGroup(group)
                        } label: {
                            Label("Split Combined Group", systemImage: "rectangle.split.2x1")
                        }
                    }

                    if group.kind == .panorama {
                        Button {
                            state.flagGroupMisclassification(
                                group,
                                correctedKind: .burst,
                                note: "Flagged Not a Panorama from Gallery context menu"
                            )
                        } label: {
                            Label("Not a Panorama → Convert to Burst", systemImage: "arrow.uturn.backward.circle")
                        }
                    }

                    Menu("Flag Group Type") {
                        Button {
                            state.flagGroupMisclassification(
                                group,
                                correctedKind: .burst,
                                note: "Flagged group type as Burst from Gallery context menu"
                            )
                        } label: {
                            Label("Set as Burst", systemImage: GroupKind.burst.systemImage)
                        }
                        .disabled(group.kind == .burst)

                        Button {
                            state.flagGroupMisclassification(
                                group,
                                correctedKind: .focusBracket,
                                note: "Flagged group type as Focus Stack from Gallery context menu"
                            )
                        } label: {
                            Label("Set as Focus Stack", systemImage: GroupKind.focusBracket.systemImage)
                        }
                        .disabled(group.kind == .focusBracket)

                        Button {
                            state.flagGroupMisclassification(
                                group,
                                correctedKind: .panorama,
                                note: "Flagged group type as Panorama from Gallery context menu"
                            )
                        } label: {
                            Label("Set as Panorama", systemImage: GroupKind.panorama.systemImage)
                        }
                        .disabled(group.kind == .panorama)
                    }
                }

                Divider()

                Button(role: .destructive) {
                    Task {
                        _ = await state.deleteAssets(
                            ids: group.assetIDs,
                            confirmLocalTrash: state.confirmLocalTrashWithDialog
                        )
                    }
                } label: {
                    Label(
                        group.count > 1 ? "Delete Group (\(group.count) Photos)…" : "Delete…",
                        systemImage: "trash"
                    )
                }
            }
        }
        .onAppear {
            state.requestGalleryGroupThumbnail(for: group)
        }
        .task(id: "\(displayedAsset?.id ?? primaryAsset?.id ?? "")-\(displayedThumbnail == nil)") {
            guard displayedThumbnail == nil, let target = displayedAsset ?? primaryAsset else { return }
            state.requestThumbnailIfNeeded(for: target, isPrefetch: false)
            // Bounded self-healing retry while the tile remains visible on screen in case a rapid
            // multi-page scroll jump temporarily overflowed `pendingThumbnailQueue` or ranking switched keyframes.
            var remainingAttempts = 8
            while remainingAttempts > 0 && !Task.isCancelled && state.thumbnails[target.id] == nil {
                remainingAttempts -= 1
                try? await Task.sleep(for: .milliseconds(180))
                guard !Task.isCancelled, state.thumbnails[target.id] == nil else { break }
                state.requestThumbnailIfNeeded(for: target, isPrefetch: false)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabelText(primaryAsset: primaryAsset))
        .accessibilityValue(
            accessibilityValueText(hasFavorite: hasFavorite)
        )
        .accessibilityHint("Click to select, Command-click or Shift-click to multi-select, double-click or press Return to open in Loupe")
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
        .accessibilityAction(named: "Open in Loupe") {
            if hasMergedMaster {
                state.jumpToMergedGroup(groupID: group.id, primaryAssetID: group.primaryAssetID)
            } else {
                state.selectGroup(group)
                state.workspaceMode = .loupe
            }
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
        isSelected: Bool,
        isMultiSelected: Bool,
        isMultiFrame: Bool,
        isHovered: Bool,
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

            // Top-right selection badge ONLY during multi-selection (> 1 tiles selected).
            if isMultiSelected {
                VStack {
                    HStack {
                        Spacer(minLength: 0)
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(Color.accentColor)
                            .background(Circle().fill(Color.black.opacity(0.76)).padding(1.5))
                    }
                    Spacer(minLength: 0)
                }
                .padding(8)
                .allowsHitTesting(false)
            }

            // Bottom-left subtle pink heart when favorited.
            if hasFavorite {
                VStack {
                    Spacer(minLength: 0)
                    HStack {
                        Image(systemName: "heart.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.pink)
                            .padding(3.5)
                            .background(Circle().fill(Color.black.opacity(0.68)))
                        Spacer(minLength: 0)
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
                .strokeBorder(borderColor(isSelected: isSelected, isHovered: isHovered), lineWidth: isSelected ? 2.5 : 1.0)
        )
        .shadow(color: .black.opacity(isSelected ? 0.40 : 0.22), radius: isSelected ? 8 : 4, y: 2)
    }

    /// Compact translucent top-left badge for multi-frame groups (`Burst`, `Focus Stack`, `Panorama`)
    /// that upgrades in place to a `10×10 pt` circular progress ring or queued clock indicator while a
    /// background merge job is active or queued for this group.
    ///
    /// Aligned with Apple's Human Interface Guidelines (https://developer.apple.com/design/human-interface-guidelines)
    /// to convey live background progress without adding badge confetti to idle tiles.
    private var multiFrameCapsule: some View {
        let mergeJob = ContextualWorkflowController.shared(for: state).activeOrQueuedJob(forGroupID: group.id)
        let isHighlighted = hasMergedMaster || mergeJob != nil

        return HStack(spacing: 4) {
            if let mergeJob {
                switch mergeJob.state {
                case let .running(_, progress):
                    ZStack {
                        Circle()
                            .stroke(Color.primary.opacity(0.22), lineWidth: 1.8)
                        Circle()
                            .trim(from: 0, to: max(0.08, progress))
                            .stroke(
                                Color.accentColor,
                                style: StrokeStyle(lineWidth: 1.8, lineCap: .round)
                            )
                            .rotationEffect(.degrees(-90))
                    }
                    .frame(width: 10, height: 10)

                    Text("\(group.count) · \(Int((progress * 100.0).rounded()))%")
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.primary)

                case .queued:
                    Image(systemName: "clock.fill")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(Color.accentColor)

                    Text("\(group.count) · Queued")
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.primary)

                case .completed, .failed:
                    if hasMergedMaster {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.green)

                        Text("Merged · \(group.count)")
                            .font(.caption2.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.primary)
                    } else {
                        Image(systemName: group.kind.systemImage)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Color.primary)

                        Text("\(group.count)")
                            .font(.caption2.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.primary)
                    }
                }
            } else if hasMergedMaster {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.green)

                Text("Merged · \(group.count)")
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.primary)
            } else {
                Image(systemName: group.kind.systemImage)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color.primary)

                Text("\(group.count)")
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.primary)
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3.5)
        .background {
            Capsule()
                .fill(.ultraThinMaterial)
                .overlay {
                    if isHighlighted {
                        Capsule()
                            .fill(mergeJob != nil ? Color.accentColor.opacity(0.24) : Color.green.opacity(0.22))
                    }
                }
        }
        .overlay(
            Capsule()
                .strokeBorder(
                    mergeJob != nil
                        ? Color.accentColor.opacity(0.55)
                        : (hasMergedMaster ? Color.green.opacity(0.55) : Color.white.opacity(0.14)),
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

    private func borderColor(isSelected: Bool, isHovered: Bool) -> Color {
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

    private func accessibilityValueText(hasFavorite: Bool) -> String {
        var parts: [String] = []
        if hasFavorite {
            parts.append("Contains favorites")
        }
        if let mergeJob = ContextualWorkflowController.shared(for: state).activeOrQueuedJob(forGroupID: group.id) {
            switch mergeJob.state {
            case let .running(_, progress):
                parts.append("Merging \(Int((progress * 100.0).rounded())) percent")
            case .queued:
                parts.append("Merge queued")
            case .completed, .failed:
                break
            }
        } else if hasMergedMaster {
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
