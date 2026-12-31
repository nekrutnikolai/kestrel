import AppKit
import KestrelCore
import SwiftUI

/// Horizontal bottom filmstrip for multi-frame groups displaying calm Tier 1 thumbnails,
/// verified burst "Best Shot" crown indicators, Pick/Reject triage flags, and native macOS
/// `⌘-Click` / `⇧-Click` multi-selection with a compact batch-delete pill.
///
/// Built with native focusable `Button` cells and VoiceOver accessibility traits per
/// Apple's Human Interface Guidelines (https://developer.apple.com/design/human-interface-guidelines).
struct FilmstripView: View {
    @Bindable var state: KestrelAppState

    var body: some View {
        let items = state.displayedFilmstripAssets
        let total = items.count
        let showFormatBadge = state.hasMixedFormats
        let multiSelectedCount = state.selectedFilmstripPhotoCount

        HStack(spacing: 0) {
            if multiSelectedCount > 1 {
                filmstripMultiSelectPill(count: multiSelectedCount)
                    .padding(.leading, 12)
                    .padding(.trailing, 4)
            }

            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 8) {
                        ForEach(Array(items.enumerated()), id: \.element.id) { index, asset in
                            let isRecommended = (state.selectedGroup?.recommendedAssetID == asset.id) &&
                                ((state.selectedGroup?.count ?? 0) > 1)
                            let isSelected = state.isAssetSelected(asset.id)
                            FilmstripItem(
                                state: state,
                                asset: asset,
                                frameNumber: index + 1,
                                totalFrames: total,
                                thumbnail: state.thumbnails[asset.id],
                                isSelected: isSelected,
                                isMultiSelected: multiSelectedCount > 1 && isSelected,
                                isRecommended: isRecommended,
                                showRAWBadge: showFormatBadge && asset.metadata.isRAW
                            ) {
                                let modifiers = NSEvent.modifierFlags.intersection([.command, .shift, .option, .control])
                                state.handleFilmstripAssetClick(asset, modifiers: modifiers)
                            }
                            .id(asset.id)
                            .onAppear {
                                state.requestThumbnailIfNeeded(for: asset)
                            }
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                }
                .onChange(of: state.selectedAssetID) { _, newID in
                    if let newID {
                        var tx = Transaction()
                        tx.disablesAnimations = true
                        tx.animation = nil
                        withTransaction(tx) {
                            proxy.scrollTo(newID, anchor: .center)
                        }
                    }
                }
            }
        }
        .frame(height: 102)
        .background(.ultraThinMaterial)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Group Filmstrip")
    }

    /// Compact leading `.ultraThinMaterial` batch action pill mounted inside `FilmstripView`
    /// only when multiple frames are selected (`> 1`), ensuring zero thumbnail obstruction and
    /// zero idle chrome per Apple's Human Interface Guidelines
    /// (https://developer.apple.com/design/human-interface-guidelines).
    ///
    /// Args:
    ///   count: Number of currently selected frames in the active filmstrip.
    ///
    /// Returns:
    ///   A compact capsule displaying selection count, destructive Delete button, and clear control.
    private func filmstripMultiSelectPill(count: Int) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 5) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .accessibilityHidden(true)

                Text("\(count) Selected")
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
            .accessibilityLabel("Delete \(count) Selected Photos")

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
            .accessibilityLabel("Clear Filmstrip Multi-Selection")
        }
        .padding(.leading, 10)
        .padding(.trailing, 7)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75)
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Filmstrip Multi-Selection Actions")
    }
}

/// Individual focusable thumbnail cell inside `FilmstripView` with calm placeholders,
/// multi-selection indicators, and VoiceOver support.
private struct FilmstripItem: View {
    @Bindable var state: KestrelAppState
    let asset: PhotoAsset
    let frameNumber: Int
    let totalFrames: Int
    let thumbnail: CGImage?
    let isSelected: Bool
    let isMultiSelected: Bool
    let isRecommended: Bool
    let showRAWBadge: Bool
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            ZStack(alignment: .topTrailing) {
                Group {
                    if let thumbnail {
                        Image(decorative: thumbnail, scale: 1.0)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    } else {
                        Color.white.opacity(0.06)
                    }
                }
                .frame(width: 90, height: 80)
                .clipped()
                .opacity(asset.pickState == .rejected ? 0.35 : 1.0)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(borderColor, lineWidth: isSelected ? 2.5 : 1)
                )

                if isMultiSelected {
                    VStack {
                        HStack {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(Color.accentColor)
                                .background(Circle().fill(Color.black.opacity(0.76)).padding(1))
                            Spacer()
                        }
                        Spacer()
                    }
                    .padding(4)
                    .allowsHitTesting(false)
                }

                HStack(spacing: 3) {
                    if isRecommended {
                        Image(systemName: "crown.fill")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.yellow)
                            .padding(3)
                            .background(.black.opacity(0.68), in: Circle())
                    }
                    if showRAWBadge {
                        Text("RAW")
                            .font(.system(size: 8, weight: .bold, design: .rounded))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 2)
                            .background(.black.opacity(0.68), in: Capsule())
                    }
                }
                .padding(4)

                if asset.pickState != .undecided || asset.isFavorite {
                    VStack {
                        Spacer()
                        HStack {
                            if asset.pickState != .undecided {
                                Image(systemName: asset.pickState == .picked ? "checkmark.circle.fill" : "xmark.circle.fill")
                                    .font(.system(size: 13))
                                    .foregroundStyle(asset.pickState == .picked ? .green : .red)
                                    .background(Circle().fill(.black.opacity(0.68)))
                            }
                            Spacer()
                            if asset.isFavorite {
                                Image(systemName: "heart.fill")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(.pink)
                                    .padding(2.5)
                                    .background(Circle().fill(.black.opacity(0.68)))
                            }
                        }
                    }
                    .padding(4)
                }
            }
        }
        .buttonStyle(.plain)
        .contextMenu {
            if state.isAssetSelected(asset.id) && state.selectedFilmstripPhotoCount > 1 {
                let batchIDs = state.effectiveSelectedAssetIDs

                Button {
                    state.selectAsset(id: asset.id)
                } label: {
                    Label("Deselect Others", systemImage: "xmark.circle")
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
                    Label("Delete \(batchIDs.count) Selected Photos…", systemImage: "trash")
                }
            } else {
                Button {
                    state.toggleFavorite(forAssetID: asset.id)
                } label: {
                    Label(
                        asset.isFavorite ? "Unfavorite" : "Favorite",
                        systemImage: asset.isFavorite ? "heart.slash" : "heart"
                    )
                }

                Button {
                    InspectorSpeciesController.shared(for: state).identifySpecies(for: asset, state: state)
                } label: {
                    Label("Identify Wildlife", systemImage: "bird")
                }

                Divider()

                Button(role: .destructive) {
                    Task {
                        _ = await state.deleteAssets(
                            ids: [asset.id],
                            confirmLocalTrash: state.confirmLocalTrashWithDialog
                        )
                    }
                } label: {
                    Label("Delete Photo…", systemImage: "trash")
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(asset.filename), frame \(frameNumber) of \(totalFrames)")
        .accessibilityValue(accessibilitySummary)
        .accessibilityHint("Click to view, Command-click or Shift-click to multi-select")
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
    }

    private var accessibilitySummary: String {
        var parts: [String] = []
        switch asset.pickState {
        case .picked: parts.append("Picked")
        case .rejected: parts.append("Rejected")
        case .undecided: parts.append("Unflagged")
        }
        if asset.isFavorite {
            parts.append("Favorited")
        }
        if asset.metadata.isRAW {
            parts.append("Camera RAW")
        }
        if isRecommended {
            parts.append("Sharpest recommended burst frame")
        }
        return parts.joined(separator: ", ")
    }

    private var borderColor: Color {
        if isSelected { return .accentColor }
        switch asset.pickState {
        case .picked: return .green.opacity(0.75)
        case .rejected: return .red.opacity(0.55)
        case .undecided: return .primary.opacity(0.15)
        }
    }
}
