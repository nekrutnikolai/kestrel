import AppKit
import CoreGraphics
import KestrelCore
import SwiftUI
import simd

/// `@MainActor` observable controller backing `LoupeCompareView` without `@State` macros.
///
/// Manages decoding of the pinned left-hand candidate frame, preserves locked pan/zoom
/// coordinates across `←`/`→` challenger switches, and tracks the user's preferred winner side.
@MainActor
@Observable
public final class LoupeCompareController {
    private static let store = NSMapTable<KestrelAppState, LoupeCompareController>.weakToStrongObjects()

    /// Returns the per-window compare controller bound to `state`.
    ///
    /// Args:
    ///   state: Shared `KestrelAppState` coordinator.
    ///
    /// Returns:
    ///   A stable `LoupeCompareController` instance scoped to the lifetime of `state`.
    public static func shared(for state: KestrelAppState) -> LoupeCompareController {
        if let existing = store.object(forKey: state) {
            return existing
        }
        let created = LoupeCompareController()
        store.setObject(created, forKey: state)
        return created
    }

    /// Which pane is currently highlighted as the preferred winner.
    enum WinnerSide: Equatable {
        case candidate
        case challenger
    }

    var candidateFrame: RenderedFrame?
    var candidateFrameAssetID: String?
    var candidateFallbackImage: CGImage?
    var isDecodingCandidate: Bool = false
    var leftDrawableSize: CGSize = CGSize(width: 800, height: 900)
    var winnerSide: WinnerSide = .candidate

    private var candidateDecodeTask: Task<Void, Never>?
    private var inFlightCandidateID: String?
    private var inFlightCandidateFullSensor: Bool = false
    private var savedLockedZoom: Float = 1.0
    private var savedLockedPan: SIMD2<Float> = .zero
    private var lastObservedSelectedAssetID: String?

    /// Resolves a valid pinned candidate asset ID strictly belonging to `state.selectedGroup`.
    ///
    /// Args:
    ///   state: Shared `KestrelAppState` coordinator.
    ///
    /// Returns:
    ///   The pinned `compareCandidateAssetID` if it belongs to `state.selectedGroup`,
    ///   otherwise `state.selectedGroup?.primaryAssetID`, or `nil` when no group is selected.
    func validCandidateID(for state: KestrelAppState) -> String? {
        guard let group = state.selectedGroup else { return nil }
        if let pinned = state.compareCandidateAssetID, group.assetIDs.contains(pinned) {
            return pinned
        }
        return group.primaryAssetID
    }

    /// Ensures a valid pinned candidate exists when compare mode becomes active and aligns
    /// the challenger pane to an adjacent frame when both panes start on the same photo.
    ///
    /// Args:
    ///   state: Shared `KestrelAppState` coordinator.
    func prepareCompareSession(state: KestrelAppState) {
        let group = state.selectedGroup
        let resolvedCandidateID = validCandidateID(for: state)

        if state.compareCandidateAssetID != resolvedCandidateID {
            state.compareCandidateAssetID = resolvedCandidateID
        }

        if let candidateID = resolvedCandidateID,
           state.selectedAssetID == candidateID,
           let members = group?.assetIDs,
           members.count > 1,
           let idx = members.firstIndex(of: candidateID) {
            let nextIdx = (idx + 1 < members.count) ? (idx + 1) : (idx - 1)
            state.selectAsset(id: members[nextIdx])
        }

        lastObservedSelectedAssetID = state.selectedAssetID
        savedLockedZoom = state.zoomScale
        savedLockedPan = state.panOffset
        winnerSide = .candidate

        if let candidateID = resolvedCandidateID {
            loadCandidateFrame(assetID: candidateID, state: state, fullSensor: state.zoomScale > 1.5)
        } else {
            teardown()
        }
    }

    /// Stops any in-flight candidate decode and clears cached candidate frames when leaving compare mode.
    func teardown() {
        candidateDecodeTask?.cancel()
        candidateDecodeTask = nil
        inFlightCandidateID = nil
        inFlightCandidateFullSensor = false
        isDecodingCandidate = false
        candidateFrame = nil
        candidateFrameAssetID = nil
        candidateFallbackImage = nil
    }

    /// Preserves locked zoom and pan offset when cycling the right-hand challenger frame.
    ///
    /// Args:
    ///   newAssetID: Newly selected challenger asset ID.
    ///   state: Shared `KestrelAppState` coordinator.
    func handleSelectedAssetChanged(to newAssetID: String?, state: KestrelAppState) {
        defer { lastObservedSelectedAssetID = newAssetID }
        guard state.isCompareModeActive, newAssetID != lastObservedSelectedAssetID else { return }

        if savedLockedZoom > 1.05, state.zoomScale <= 1.01, state.panOffset == .zero {
            state.zoomScale = savedLockedZoom
            state.panOffset = savedLockedPan
            state.upgradeToFullSensorIfNeeded()
        }
    }

    /// Records user-driven zoom or pan updates so they stay locked across challenger changes.
    ///
    /// Args:
    ///   state: Shared `KestrelAppState` coordinator.
    func recordViewportTransform(from state: KestrelAppState) {
        guard state.selectedAssetID == lastObservedSelectedAssetID else { return }
        savedLockedZoom = state.zoomScale
        savedLockedPan = state.panOffset
    }

    /// Loads preview and GPU frame buffers for the pinned left-hand candidate photo.
    ///
    /// Args:
    ///   assetID: Candidate `PhotoAsset.id`.
    ///   state: Shared `KestrelAppState` coordinator.
    ///   fullSensor: Whether to decode full 1:1 sensor resolution.
    func loadCandidateFrame(assetID: String, state: KestrelAppState, fullSensor: Bool) {
        if candidateFrameAssetID == assetID,
           let existing = candidateFrame,
           (!fullSensor || existing.isFullSensor) {
            return
        }
        if isDecodingCandidate,
           inFlightCandidateID == assetID,
           (!fullSensor || inFlightCandidateFullSensor) {
            return
        }

        candidateDecodeTask?.cancel()
        guard let asset = state.asset(forID: assetID) else {
            candidateFrame = nil
            candidateFrameAssetID = nil
            candidateFallbackImage = nil
            inFlightCandidateID = nil
            inFlightCandidateFullSensor = false
            return
        }

        if candidateFrameAssetID != assetID {
            candidateFrame = nil
            candidateFrameAssetID = nil
        }
        candidateFallbackImage = state.thumbnails[assetID]
        isDecodingCandidate = true
        inFlightCandidateID = assetID
        inFlightCandidateFullSensor = fullSensor

        let renderer = state.services.imageRenderer
        let photoSource = state.services.photoSource

        candidateDecodeTask = Task { [weak self] in
            guard let self else { return }
            do {
                if self.candidateFrameAssetID != assetID {
                    if let thumb = state.thumbnails[assetID] {
                        self.candidateFallbackImage = thumb
                        if let preview = try? await renderer.uploadPreview(thumb),
                           !Task.isCancelled, state.compareCandidateAssetID == assetID {
                            self.candidateFrame = preview
                            self.candidateFrameAssetID = assetID
                        }
                    } else if let fastThumb = try? await photoSource.loadThumbnail(
                        for: asset,
                        maxPixelSize: 640,
                        fastFormat: true
                    ), !Task.isCancelled, state.compareCandidateAssetID == assetID {
                        self.candidateFallbackImage = fastThumb
                        if let preview = try? await renderer.uploadPreview(fastThumb),
                           !Task.isCancelled, state.compareCandidateAssetID == assetID {
                            self.candidateFrame = preview
                            self.candidateFrameAssetID = assetID
                        }
                    }
                }

                try Task.checkCancellation()

                let decoded = try await renderer.decodeFrame(
                    for: asset,
                    fullSensor: fullSensor,
                    onDownloadProgress: nil
                )
                try Task.checkCancellation()
                guard state.compareCandidateAssetID == assetID else { return }

                self.candidateFrame = decoded.frame
                self.candidateFrameAssetID = assetID
                self.isDecodingCandidate = false
                self.inFlightCandidateID = nil
                self.inFlightCandidateFullSensor = false
            } catch is CancellationError {
                return
            } catch {
                guard state.compareCandidateAssetID == assetID else { return }
                self.isDecodingCandidate = false
                self.inFlightCandidateID = nil
                self.inFlightCandidateFullSensor = false
            }
        }
    }

    /// Upgrades the pinned candidate pane to full sensor resolution when zoomed above 1.5x.
    ///
    /// Args:
    ///   state: Shared `KestrelAppState` coordinator.
    func upgradeCandidateToFullSensor(state: KestrelAppState) {
        guard let candidateID = validCandidateID(for: state),
              candidateFrame?.isFullSensor != true else { return }
        loadCandidateFrame(assetID: candidateID, state: state, fullSensor: true)
    }

    /// Swaps the pinned left-hand candidate and right-hand challenger frames while keeping zoom locked.
    ///
    /// Args:
    ///   state: Shared `KestrelAppState` coordinator.
    func swapCandidate(state: KestrelAppState) {
        guard let group = state.selectedGroup,
              let currentSelectedID = state.selectedAssetID,
              group.assetIDs.contains(currentSelectedID) else { return }
        let previousCandidateID = validCandidateID(for: state)
        guard let previousCandidateID, previousCandidateID != currentSelectedID else { return }

        let zoom = state.zoomScale
        let pan = state.panOffset
        let previousCandidateFrame = candidateFrame
        let previousCandidateFallback = candidateFallbackImage

        // Promote the right-hand challenger to become the new left-hand candidate.
        candidateFrame = state.activeFrame
        candidateFrameAssetID = currentSelectedID
        candidateFallbackImage = state.activeFallbackImage ?? state.thumbnails[currentSelectedID]
        state.compareCandidateAssetID = currentSelectedID

        // Move the prior candidate to the right-hand pane and preserve locked zoom/pan.
        savedLockedZoom = zoom
        savedLockedPan = pan
        state.selectAsset(id: previousCandidateID)
        if previousCandidateFrame != nil {
            state.activeFrame = previousCandidateFrame
            state.activeFrameAssetID = previousCandidateID
            state.activeFallbackImage = previousCandidateFallback
        }
        state.zoomScale = zoom
        state.panOffset = pan
        lastObservedSelectedAssetID = previousCandidateID
        winnerSide = .candidate

        loadCandidateFrame(assetID: currentSelectedID, state: state, fullSensor: zoom > 1.5)
        state.showTransientHUD("Swapped Candidate")
    }

    /// Resolves the winning photo ID according to the currently selected `winnerSide` pane.
    ///
    /// Args:
    ///   state: Shared `KestrelAppState` coordinator.
    ///
    /// Returns:
    ///   The winning `PhotoAsset.id`, falling back to the opposite pane if unavailable.
    func resolvedWinnerAssetID(for state: KestrelAppState) -> String? {
        let candidateID = validCandidateID(for: state)
        switch winnerSide {
        case .candidate:
            return candidateID ?? state.selectedAssetID
        case .challenger:
            return state.selectedAssetID ?? candidateID
        }
    }

    /// Toggles favorite status on the currently focused winner pane's photo.
    ///
    /// Args:
    ///   state: Shared `KestrelAppState` coordinator.
    func toggleFavoriteOnWinner(state: KestrelAppState) {
        guard let winnerID = resolvedWinnerAssetID(for: state) else { return }
        state.toggleFavorite(forAssetID: winnerID)
    }

    /// Keeps the active winner frame and safely moves all other frames in the
    /// group to Apple Photos Recently Deleted or macOS Trash.
    ///
    /// Args:
    ///   state: Shared `KestrelAppState` coordinator.
    ///   confirmLocalTrash: When `true`, shows a confirmation alert before moving local files to macOS Trash.
    ///
    /// Note:
    ///   Follows Apple's Human Interface Guidelines (https://developer.apple.com/design/human-interface-guidelines)
    ///   for reversible photo culling from a 2-up compare session.
    public func keepWinnerAndDeleteRest(state: KestrelAppState, confirmLocalTrash: Bool = true) {
        let winnerID = resolvedWinnerAssetID(for: state)
        state.triggerKeepOnlySelectedInGroup(
            winnerAssetID: winnerID,
            inGroupID: state.selectedGroupID,
            confirmLocalTrash: confirmLocalTrash
        )
    }
}

/// Side-by-side 2-Up Synced 100% Loupe Compare view activated via `C` (`state.isCompareModeActive`).
///
/// Pins the candidate frame on the left and displays the active `state.selectedAsset` on the right
/// (cycled with `←`/`→`), sharing locked `$state.zoomScale` and `$state.panOffset` across both panes.
/// Adheres to Apple's Human Interface Guidelines (https://developer.apple.com/design/human-interface-guidelines)
/// with neutral dark surround chrome and a single whisper-quiet floating bottom pill.
public struct LoupeCompareView: View {
    @Bindable var state: KestrelAppState
    private let controller: LoupeCompareController

    /// Creates a 2-up synced compare canvas bound to `KestrelAppState`.
    ///
    /// Args:
    ///   state: Shared `@MainActor` `KestrelAppState` coordinator.
    public init(state: KestrelAppState) {
        self.state = state
        self.controller = LoupeCompareController.shared(for: state)
    }

    public var body: some View {
        let candidateID = controller.validCandidateID(for: state)
        let candidateAsset = state.asset(forID: candidateID)
        let challengerAsset = state.selectedAsset

        ZStack {
            Color(red: 0.118, green: 0.118, blue: 0.125)

            HStack(spacing: 1) {
                comparePane(
                    roleTitle: "Candidate",
                    asset: candidateAsset,
                    frame: controller.candidateFrame,
                    fallbackImage: controller.candidateFallbackImage ?? candidateID.flatMap { state.thumbnails[$0] },
                    drawableSize: Binding(
                        get: { controller.leftDrawableSize },
                        set: { controller.leftDrawableSize = $0 }
                    ),
                    isWinnerSelected: controller.winnerSide == .candidate,
                    onSelectWinner: { controller.winnerSide = .candidate }
                )

                Rectangle()
                    .fill(Color.white.opacity(0.14))
                    .frame(width: 1)

                comparePane(
                    roleTitle: "Compare",
                    asset: challengerAsset,
                    frame: state.activeFrame,
                    fallbackImage: state.activeFallbackImage ?? challengerAsset.flatMap { state.thumbnails[$0.id] },
                    drawableSize: $state.viewportDrawableSize,
                    isWinnerSelected: controller.winnerSide == .challenger,
                    onSelectWinner: { controller.winnerSide = .challenger }
                )
            }

            VStack {
                Spacer()
                floatingComparePill(
                    canSwap: candidateID != nil && challengerAsset?.id != nil && candidateID != challengerAsset?.id
                )
                .padding(.bottom, 16)
            }
        }
        .environment(\.colorScheme, .dark)
        .onAppear {
            controller.prepareCompareSession(state: state)
        }
        .onDisappear {
            controller.teardown()
        }
        .onChange(of: state.compareCandidateAssetID) { _, newCandidateID in
            if let newCandidateID,
               newCandidateID == controller.validCandidateID(for: state) {
                controller.loadCandidateFrame(
                    assetID: newCandidateID,
                    state: state,
                    fullSensor: state.zoomScale > 1.5
                )
            }
        }
        .onChange(of: state.selectedAssetID) { _, newID in
            controller.handleSelectedAssetChanged(to: newID, state: state)
        }
        .onChange(of: state.zoomScale) { _, newZoom in
            controller.recordViewportTransform(from: state)
            if newZoom > 1.5 {
                controller.upgradeCandidateToFullSensor(state: state)
            }
        }
        .onChange(of: state.panOffset) { _, _ in
            controller.recordViewportTransform(from: state)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("2-Up Synced Compare")
    }

    private func comparePane(
        roleTitle: String,
        asset: PhotoAsset?,
        frame: RenderedFrame?,
        fallbackImage: CGImage?,
        drawableSize: Binding<CGSize>,
        isWinnerSelected: Bool,
        onSelectWinner: @escaping () -> Void
    ) -> some View {
        let frameIndex = asset.flatMap { target in
            state.selectedGroup?.assetIDs.firstIndex(of: target.id).map { $0 + 1 }
        }
        let isRecommended = asset != nil
            && state.selectedGroup?.recommendedAssetID == asset?.id
            && (state.selectedGroup?.count ?? 0) > 1

        return ZStack(alignment: .topLeading) {
            Color(red: 0.118, green: 0.118, blue: 0.125)

            if frame != nil || fallbackImage != nil {
                state.viewportProvider.makeViewport(
                    frame: frame,
                    fallbackImage: fallbackImage,
                    zoomScale: $state.zoomScale,
                    panOffset: $state.panOffset,
                    drawableSize: drawableSize,
                    exposureEV: state.exposureEV,
                    focusPeaking: state.showFocusPeaking,
                    accessibilityDescription: paneAccessibilityLabel(roleTitle: roleTitle, asset: asset),
                    onDoubleClick: { state.toggleZoom100() },
                    onHighZoomRequested: {
                        state.upgradeToFullSensorIfNeeded()
                        controller.upgradeCandidateToFullSensor(state: state)
                    }
                )
            } else {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            Button(action: onSelectWinner) {
                HStack(spacing: 6) {
                    Text(roleTitle)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(isWinnerSelected ? Color.accentColor : .primary)

                    if let frameIndex {
                        Text("#\(frameIndex)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }

                    if let filename = asset?.filename {
                        Text(filename)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: 160, alignment: .leading)
                    }

                    if isRecommended {
                        Image(systemName: "crown.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(.yellow)
                    }

                    if asset?.isFavorite == true {
                        Image(systemName: "heart.fill")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.pink)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(
                            isWinnerSelected ? Color.accentColor.opacity(0.8) : Color.white.opacity(0.12),
                            lineWidth: isWinnerSelected ? 1.5 : 0.75
                        )
                )
            }
            .buttonStyle(.plain)
            .padding(12)
            .help("Click to mark this side as winner")
            .accessibilityLabel("\(roleTitle) frame selector")
            .accessibilityAddTraits(isWinnerSelected ? [.isButton, .isSelected] : [.isButton])
        }
        .overlay(
            Rectangle()
                .strokeBorder(
                    isWinnerSelected ? Color.accentColor.opacity(0.45) : Color.clear,
                    lineWidth: 2
                )
                .allowsHitTesting(false)
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func floatingComparePill(canSwap: Bool) -> some View {
        let winnerAsset = state.asset(forID: controller.resolvedWinnerAssetID(for: state))
        let isWinnerFavorite = winnerAsset?.isFavorite ?? false

        return HStack(spacing: 10) {
            Button {
                state.toggleZoom100()
            } label: {
                Text(state.zoomScale > 1.05 ? "\(state.formattedZoomPercentage) · Fit" : "100%")
                    .font(.caption.monospacedDigit().weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
            }
            .buttonStyle(.plain)
            .help("Toggle synced Fit / 1:1 Actual Size (Space or Z)")

            Divider()
                .frame(height: 16)

            Button {
                controller.swapCandidate(state: state)
            } label: {
                Label("Swap Candidate", systemImage: "arrow.left.arrow.right")
                    .font(.caption.weight(.medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(!canSwap)
            .help("Promote the right-hand frame to be the pinned Candidate")

            Button {
                controller.toggleFavoriteOnWinner(state: state)
            } label: {
                Label(
                    isWinnerFavorite ? "Favorited" : "Favorite",
                    systemImage: isWinnerFavorite ? "heart.fill" : "heart"
                )
                .font(.caption.weight(.medium))
                .foregroundStyle(isWinnerFavorite ? Color.pink : Color.primary)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(winnerAsset == nil)
            .help(isWinnerFavorite ? "Unfavorite the selected frame (.)" : "Favorite the selected frame (.)")
            .accessibilityLabel(isWinnerFavorite ? "Unfavorite selected compare frame" : "Favorite selected compare frame")

            if (state.selectedGroup?.count ?? 0) > 1 {
                Button {
                    controller.keepWinnerAndDeleteRest(
                        state: state,
                        confirmLocalTrash: state.confirmLocalTrashWithDialog
                    )
                } label: {
                    Label("Keep Only This", systemImage: "checkmark.circle.badge.xmark")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .help("Keep the selected winner and move the rest of this group to Recently Deleted / Trash (⌥⌫)")
                .accessibilityLabel("Keep only this frame and delete rest of burst")
            }

            Button {
                state.isCompareModeActive = false
                state.compareCandidateAssetID = nil
            } label: {
                Text("Exit")
                    .font(.caption.weight(.medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .keyboardShortcut(.escape, modifiers: [])
            .help("Exit Compare Mode (Esc)")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75)
        )
        .shadow(color: .black.opacity(0.28), radius: 12, y: 4)
    }

    private func paneAccessibilityLabel(roleTitle: String, asset: PhotoAsset?) -> String {
        guard let asset else { return "\(roleTitle) pane, no photo selected" }
        return asset.isFavorite
            ? "\(roleTitle): \(asset.filename), favorited"
            : "\(roleTitle): \(asset.filename)"
    }
}
