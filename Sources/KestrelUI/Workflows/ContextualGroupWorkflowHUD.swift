import AppKit
import CoreGraphics
import KestrelCore
import SwiftUI
import simd

/// Shared `@MainActor` observable controller coordinating `ContextualGroupWorkflowHUD`
/// and `MergedMasterCanvasOverlay` without `@State` macros.
///
/// Tracks in-flight focus-stacking and panorama-stitching tasks (with live stage labels
/// and cancellation), interactive split-wipe state, and manual group reclassify/split undo.
@MainActor
@Observable
public final class ContextualWorkflowController {
    private static let store = NSMapTable<KestrelAppState, ContextualWorkflowController>.weakToStrongObjects()

    /// Returns the per-window contextual workflow controller scoped to `state`.
    ///
    /// Args:
    ///   state: Shared `KestrelAppState` coordinator.
    ///
    /// Returns:
    ///   A persistent `ContextualWorkflowController` for the lifetime of `state`.
    public static func shared(for state: KestrelAppState) -> ContextualWorkflowController {
        if let existing = store.object(forKey: state) {
            return existing
        }
        let created = ContextualWorkflowController()
        store.setObject(created, forKey: state)
        return created
    }

    // MARK: - Focus Stack Preview & Task State

    public var focusPreviewMode: FocusStackPreviewMode = .result
    public var splitPosition: Double = 0.5
    public var hiddenMergedGroupIDs: Set<String> = []
    public var isMergingFocusStack: Bool = false
    public var activeFocusGroupID: String?
    public var focusStackStageLabel: String = ""
    public var focusStackProgress: Double = 0.0

    // MARK: - Panorama Controls & Task State

    public var panoramaProjection: PanoramaProjection = .auto
    public var horizonAngleDegrees: Double = 0.0
    public var panoramaAutoCrop: Bool = true
    public var isStitchingPanorama: Bool = false
    public var activePanoramaGroupID: String?
    public var panoramaStageLabel: String = ""
    public var panoramaProgress: Double = 0.0

    // MARK: - Overlay Pinch-Zoom & Drag-Pan Gesture Baselines

    public var pinchStartZoomScale: Float?
    public var dragStartPanOffset: SIMD2<Float>?

    private var activeFocusTask: Task<Void, Never>?
    private var activeFocusTaskID: UUID?
    private var activePanoramaTask: Task<Void, Never>?
    private var activePanoramaTaskID: UUID?

    /// Cancels all in-flight focus-stack and panorama tasks and clears transient overlay state.
    ///
    /// Args:
    ///   state: Shared `KestrelAppState` coordinator.
    public func cancelAllOperations(state: KestrelAppState) {
        cancelFocusStackMerge(state: state)
        cancelPanoramaStitch(state: state)
        hiddenMergedGroupIDs.removeAll()
        pinchStartZoomScale = nil
        dragStartPanOffset = nil
    }

    /// Whether the merged master canvas overlay should currently render for the given group ID.
    ///
    /// Args:
    ///   groupID: Active `PhotoGroup.id`.
    ///   state: Shared `KestrelAppState` coordinator.
    ///
    /// Returns:
    ///   `true` if a merged Focus Stack or Panorama exists for `groupID` and is not hidden.
    public func isShowingMergedOverlay(for groupID: String, state: KestrelAppState) -> Bool {
        guard !hiddenMergedGroupIDs.contains(groupID) else { return false }
        return state.focusStackResults[groupID] != nil || state.panoramaResults[groupID] != nil
    }

    /// Toggles whether the merged master overlay is shown for `groupID`.
    ///
    /// Args:
    ///   groupID: Target `PhotoGroup.id`.
    public func toggleMergedOverlayVisibility(for groupID: String) {
        if hiddenMergedGroupIDs.contains(groupID) {
            hiddenMergedGroupIDs.remove(groupID)
        } else {
            hiddenMergedGroupIDs.insert(groupID)
        }
    }

    // MARK: - Focus Stack Actions

    /// Toggles inclusion of `assetID` in the focus stack merge for `groupID`.
    ///
    /// Args:
    ///   assetID: Member slice `PhotoAsset.id`.
    ///   groupID: Owning focus-bracket `PhotoGroup.id`.
    ///   state: Shared `KestrelAppState` coordinator.
    public func toggleFocusSliceExclusion(assetID: String, in groupID: String, state: KestrelAppState) {
        var excluded = state.excludedFocusSliceIDs[groupID] ?? []
        if excluded.contains(assetID) {
            excluded.remove(assetID)
            state.showTransientHUD("Slice Included")
        } else {
            excluded.insert(assetID)
            state.showTransientHUD("Slice Excluded")
        }
        state.excludedFocusSliceIDs[groupID] = excluded
    }

    /// Runs `state.services.focusStacker.mergeFocusStack` asynchronously with live stage reporting.
    ///
    /// Args:
    ///   group: Active focus-bracket `PhotoGroup`.
    ///   state: Shared `KestrelAppState` coordinator.
    public func startFocusStackMerge(group: PhotoGroup, state: KestrelAppState) {
        activeFocusTask?.cancel()

        let assetLookup = state.assetsByIDSnapshot
        let memberAssets = group.assetIDs.compactMap { assetLookup[$0] }
        let excluded = state.excludedFocusSliceIDs[group.id] ?? []
        let includedCount = memberAssets.count - memberAssets.filter { excluded.contains($0.id) }.count

        guard includedCount >= 2 else {
            state.errorMessage = "Include at least 2 slices to merge a focus stack."
            return
        }

        let taskID = UUID()
        let gen = state.sourceGeneration
        activeFocusTaskID = taskID
        isMergingFocusStack = true
        activeFocusGroupID = group.id
        focusStackStageLabel = FocusStackStage.decoding.rawValue
        focusStackProgress = 0.0

        let request = FocusStackRequest(
            groupID: group.id,
            assets: memberAssets,
            excludedAssetIDs: excluded,
            referenceAssetID: group.primaryAssetID
        )
        let focusStacker = state.services.focusStacker

        activeFocusTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await focusStacker.mergeFocusStack(request) { stage, progress in
                    Task { @MainActor in
                        guard self.activeFocusTaskID == taskID else { return }
                        self.focusStackStageLabel = stage.rawValue
                        self.focusStackProgress = progress
                    }
                }
                try Task.checkCancellation()
                guard self.activeFocusTaskID == taskID, state.sourceGeneration == gen else { return }
                state.storeFocusStackResult(result, for: group.id)
                self.hiddenMergedGroupIDs.remove(group.id)
                self.focusPreviewMode = .result
                self.isMergingFocusStack = false
                self.activeFocusGroupID = nil
                self.activeFocusTaskID = nil
                state.showTransientHUD("Merged \(result.fusedSliceCount) Slices")
            } catch is CancellationError {
                if self.activeFocusTaskID == taskID {
                    self.isMergingFocusStack = false
                    self.activeFocusGroupID = nil
                    self.activeFocusTaskID = nil
                    if state.sourceGeneration == gen {
                        state.showTransientHUD("Focus Stack Cancelled")
                    }
                }
            } catch {
                if self.activeFocusTaskID == taskID {
                    self.isMergingFocusStack = false
                    self.activeFocusGroupID = nil
                    self.activeFocusTaskID = nil
                    if state.sourceGeneration == gen {
                        state.errorMessage = "Focus stack failed: \(error.localizedDescription)"
                    }
                }
            }
        }
    }

    /// Cancels any active focus-stack merge operation.
    ///
    /// Args:
    ///   state: Shared `KestrelAppState` coordinator.
    public func cancelFocusStackMerge(state: KestrelAppState) {
        _ = state
        activeFocusTaskID = nil
        activeFocusTask?.cancel()
        activeFocusTask = nil
        isMergingFocusStack = false
        activeFocusGroupID = nil
    }

    // MARK: - Panorama Actions

    /// Runs `state.services.panoramaStitcher.stitchPanorama` asynchronously with live progress.
    ///
    /// Args:
    ///   group: Active panorama `PhotoGroup`.
    ///   state: Shared `KestrelAppState` coordinator.
    public func startPanoramaStitch(group: PhotoGroup, state: KestrelAppState) {
        activePanoramaTask?.cancel()

        let assetLookup = state.assetsByIDSnapshot
        let memberAssets = group.assetIDs.compactMap { assetLookup[$0] }
        guard memberAssets.count >= 2 else {
            state.errorMessage = "A panorama requires at least 2 frames."
            return
        }

        let taskID = UUID()
        let gen = state.sourceGeneration
        activePanoramaTaskID = taskID
        isStitchingPanorama = true
        activePanoramaGroupID = group.id
        panoramaStageLabel = "Aligning Frames"
        panoramaProgress = 0.0

        let request = PanoramaRequest(
            groupID: group.id,
            assets: memberAssets,
            projection: panoramaProjection,
            horizonAngleDegrees: horizonAngleDegrees,
            autoCrop: panoramaAutoCrop
        )
        let stitcher = state.services.panoramaStitcher

        activePanoramaTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await stitcher.stitchPanorama(request) { stage, progress in
                    Task { @MainActor in
                        guard self.activePanoramaTaskID == taskID else { return }
                        self.panoramaStageLabel = stage
                        self.panoramaProgress = progress
                    }
                }
                try Task.checkCancellation()
                guard self.activePanoramaTaskID == taskID, state.sourceGeneration == gen else { return }
                state.storePanoramaResult(result, for: group.id)
                self.hiddenMergedGroupIDs.remove(group.id)
                self.isStitchingPanorama = false
                self.activePanoramaGroupID = nil
                self.activePanoramaTaskID = nil
                state.showTransientHUD("Panorama Stitched (\(result.resolvedProjection.rawValue))")
            } catch is CancellationError {
                if self.activePanoramaTaskID == taskID {
                    self.isStitchingPanorama = false
                    self.activePanoramaGroupID = nil
                    self.activePanoramaTaskID = nil
                    if state.sourceGeneration == gen {
                        state.showTransientHUD("Panorama Cancelled")
                    }
                }
            } catch {
                if self.activePanoramaTaskID == taskID {
                    self.isStitchingPanorama = false
                    self.activePanoramaGroupID = nil
                    self.activePanoramaTaskID = nil
                    if state.sourceGeneration == gen {
                        state.errorMessage = "Panorama stitch failed: \(error.localizedDescription)"
                    }
                }
            }
        }
    }

    /// Cancels any in-flight panorama stitching operation.
    ///
    /// Args:
    ///   state: Shared `KestrelAppState` coordinator.
    public func cancelPanoramaStitch(state: KestrelAppState) {
        _ = state
        activePanoramaTaskID = nil
        activePanoramaTask?.cancel()
        activePanoramaTask = nil
        isStitchingPanorama = false
        activePanoramaGroupID = nil
    }

    // MARK: - Group Reclassification & Splitting with Full Undo/Redo

    /// Reclassifies `group` to `newKind` via `KestrelAppState.flagGroupMisclassification`
    /// with persistent SQLite overrides, feedback logging, and Undo/Redo support.
    ///
    /// Args:
    ///   group: Target `PhotoGroup`.
    ///   newKind: Desired `GroupKind`.
    ///   state: Shared `KestrelAppState` coordinator.
    public func reclassifyGroup(_ group: PhotoGroup, to newKind: GroupKind, state: KestrelAppState) {
        guard group.kind != newKind else { return }
        state.flagGroupMisclassification(
            group,
            correctedKind: newKind,
            note: "Manual HUD reclassification"
        )
    }

    /// Splits `group` before `assetID` via `state.services.grouper` with Undo/Redo support.
    ///
    /// Args:
    ///   group: Target `PhotoGroup`.
    ///   assetID: Member `PhotoAsset.id` starting the second group.
    ///   state: Shared `KestrelAppState` coordinator.
    public func splitGroup(_ group: PhotoGroup, beforeAssetID assetID: String, state: KestrelAppState) {
        let splitResult = state.services.grouper.splitGroup(group, beforeAssetID: assetID)
        guard splitResult.count > 1,
              let idx = state.groupIndex(forID: group.id) else { return }

        let containingGroupID = splitResult.first(where: { $0.assetIDs.contains(assetID) })?.id ?? splitResult.first?.id

        applyGroupsMutation(
            range: idx..<(idx + 1),
            replacementSlice: splitResult,
            selectedGroupID: containingGroupID,
            actionName: "Split Group",
            hudMessage: "Group Split into \(splitResult.count)",
            state: state
        )
    }

    /// Merges `group` with the immediately following group in `state.groups` with Undo/Redo support.
    ///
    /// Args:
    ///   group: Currently selected `PhotoGroup`.
    ///   state: Shared `KestrelAppState` coordinator.
    public func mergeWithNextGroup(_ group: PhotoGroup, state: KestrelAppState) {
        guard let idx = state.groupIndex(forID: group.id),
              idx + 1 < state.groups.count else { return }

        let nextGroup = state.groups[idx + 1]
        let targetKind: GroupKind? = (group.kind == .single) ? nil : group.kind
        guard let merged = state.services.grouper.mergeGroups([group, nextGroup], as: targetKind) else {
            return
        }

        applyGroupsMutation(
            range: idx..<(idx + 2),
            replacementSlice: [merged],
            selectedGroupID: merged.id,
            actionName: "Merge with Next Group",
            hudMessage: "Merged \(merged.count) Photos",
            state: state
        )
    }

    private func applyGroupsMutation(
        range: Range<Int>,
        replacementSlice: [PhotoGroup],
        expectedCurrentIDs: [String]? = nil,
        fallbackGroups: [PhotoGroup]? = nil,
        selectedGroupID nextSelectedID: String?,
        actionName: String,
        hudMessage: String,
        state: KestrelAppState
    ) {
        let previousSelectedGroupID = state.selectedGroupID

        // Resolve the target range in O(1), relocating via `groupIndex(forID:)` if background chunk refinement shifted indices,
        // and falling back to full replacement only if the target slice bounds no longer exist.
        var resolvedRange: Range<Int>?
        if range.lowerBound >= 0, range.upperBound <= state.groups.count {
            if let expectedCurrentIDs {
                if state.groups[range].map(\.id) == expectedCurrentIDs {
                    resolvedRange = range
                }
            } else {
                resolvedRange = range
            }
        }
        if resolvedRange == nil,
           let expectedCurrentIDs,
           let firstID = expectedCurrentIDs.first,
           let relocatedStart = state.groupIndex(forID: firstID),
           relocatedStart + expectedCurrentIDs.count <= state.groups.count {
            let candidateRange = relocatedStart..<(relocatedStart + expectedCurrentIDs.count)
            if state.groups[candidateRange].map(\.id) == expectedCurrentIDs {
                resolvedRange = candidateRange
            }
        }

        if let targetRange = resolvedRange {
            let previousSlice = Array(state.groups[targetRange])
            let inverseRange = targetRange.lowerBound..<(targetRange.lowerBound + replacementSlice.count)
            let replacementIDs = replacementSlice.map(\.id)

            state.groups.replaceSubrange(targetRange, with: replacementSlice)
            state.selectedGroupID = nextSelectedID
            state.showTransientHUD(hudMessage)

            state.undoManager.setActionName(actionName)
            state.undoManager.registerUndo(withTarget: self) { target in
                MainActor.assumeIsolated {
                    target.applyGroupsMutation(
                        range: inverseRange,
                        replacementSlice: previousSlice,
                        expectedCurrentIDs: replacementIDs,
                        selectedGroupID: previousSelectedGroupID,
                        actionName: actionName,
                        hudMessage: "Undid \(actionName)",
                        state: state
                    )
                }
            }
        } else if let fallbackGroups {
            let currentFullSnapshot = state.groups
            state.groups = fallbackGroups
            state.selectedGroupID = nextSelectedID
            state.showTransientHUD(hudMessage)

            state.undoManager.setActionName(actionName)
            state.undoManager.registerUndo(withTarget: self) { target in
                MainActor.assumeIsolated {
                    target.applyGroupsMutation(
                        range: 0..<0,
                        replacementSlice: [],
                        expectedCurrentIDs: ["__fallback__"],
                        fallbackGroups: currentFullSnapshot,
                        selectedGroupID: previousSelectedGroupID,
                        actionName: actionName,
                        hudMessage: "Undid \(actionName)",
                        state: state
                    )
                }
            }
        }
    }
}

/// Whisper-quiet Pixelmator-style contextual floating HUD rendered above the filmstrip
/// when inspecting a Focus Stack, Panorama, or multi-frame group.
///
/// Follows Apple's Human Interface Guidelines (https://developer.apple.com/design/human-interface-guidelines):
/// collapses completely for 1-frame Singles, surfaces live progress with clean cancellation,
/// and registers Undo/Redo for manual group reclassification and splitting.
public struct ContextualGroupWorkflowHUD: View {
    @Bindable var state: KestrelAppState
    private let controller: ContextualWorkflowController

    /// Creates the contextual group workflow bar bound to `KestrelAppState`.
    ///
    /// Args:
    ///   state: Shared `@MainActor` `KestrelAppState` coordinator.
    public init(state: KestrelAppState) {
        self.state = state
        self.controller = ContextualWorkflowController.shared(for: state)
    }

    public var body: some View {
        if let group = state.selectedGroup, shouldDisplayHUD(for: group) {
            HStack(spacing: 12) {
                switch group.kind {
                case .focusBracket:
                    focusStackControls(for: group)
                case .panorama:
                    panoramaControls(for: group)
                case .burst, .single:
                    multiFrameBurstControls(for: group)
                }

                Divider()
                    .frame(height: 16)

                groupActionsMenu(for: group)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75)
            )
            .shadow(color: .black.opacity(0.24), radius: 10, y: 3)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("\(group.kind.displayName) workflow controls")
        }
    }

    private func shouldDisplayHUD(for group: PhotoGroup) -> Bool {
        group.kind == .focusBracket || group.kind == .panorama || group.count > 1
    }

    // MARK: - Focus Stack HUD Controls

    @ViewBuilder
    private func focusStackControls(for group: PhotoGroup) -> some View {
        let excludedSet = state.excludedFocusSliceIDs[group.id] ?? []
        let includedCount = max(0, group.count - excludedSet.count)
        let mergedResult = state.focusStackResults[group.id]

        HStack(spacing: 10) {
            Label {
                Text(
                    excludedSet.isEmpty
                        ? "Focus Stack · \(group.count) slices"
                        : "Focus Stack · \(includedCount)/\(group.count) slices"
                )
                .font(.caption.monospacedDigit().weight(.medium))
            } icon: {
                Image(systemName: "camera.metering.multispot")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if controller.isMergingFocusStack && controller.activeFocusGroupID == group.id {
                Divider().frame(height: 14)

                HStack(spacing: 6) {
                    ProgressView(value: controller.focusStackProgress)
                        .progressViewStyle(.linear)
                        .frame(width: 68)
                    Text(controller.focusStackStageLabel)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Button("Cancel") {
                        controller.cancelFocusStackMerge(state: state)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            } else if mergedResult != nil {
                Divider().frame(height: 14)

                Picker("Focus Stack Preview", selection: Binding(
                    get: { controller.focusPreviewMode },
                    set: { newMode in
                        controller.focusPreviewMode = newMode
                        controller.hiddenMergedGroupIDs.remove(group.id)
                    }
                )) {
                    ForEach(FocusStackPreviewMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.small)
                .frame(width: 210)
                .accessibilityLabel("Focus stack preview mode")

                Button {
                    controller.toggleMergedOverlayVisibility(for: group.id)
                } label: {
                    Image(
                        systemName: controller.isShowingMergedOverlay(for: group.id, state: state)
                            ? "eye.fill"
                            : "eye.slash"
                    )
                    .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(
                    controller.isShowingMergedOverlay(for: group.id, state: state)
                        ? "Temporarily view source slices"
                        : "Show merged focus stack"
                )
                .accessibilityLabel(
                    controller.isShowingMergedOverlay(for: group.id, state: state)
                        ? "Hide merged focus stack preview"
                        : "Show merged focus stack preview"
                )

                Button("Re-Merge") {
                    controller.startFocusStackMerge(group: group, state: state)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Re-merge focus stack with current slice selection")

                Button {
                    state.flagGroupMisclassification(
                        group,
                        correctedKind: .burst,
                        note: "Flagged Not a Focus Stack from Loupe HUD"
                    )
                } label: {
                    Label("Not a Stack", systemImage: "arrow.uturn.backward.circle")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Flag misclassified focus stack and convert to Burst")
            } else {
                Divider().frame(height: 14)

                if let selectedID = state.selectedAssetID, group.assetIDs.contains(selectedID) {
                    let isExcluded = excludedSet.contains(selectedID)
                    Button {
                        controller.toggleFocusSliceExclusion(assetID: selectedID, in: group.id, state: state)
                    } label: {
                        Label(
                            isExcluded ? "Excluded" : "Include Slice",
                            systemImage: isExcluded ? "slash.circle" : "checkmark.circle.fill"
                        )
                        .font(.caption.weight(.medium))
                        .foregroundStyle(isExcluded ? .orange : .primary)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Exclude or include the current slice before merging")
                }

                Button {
                    state.flagGroupMisclassification(
                        group,
                        correctedKind: .burst,
                        note: "Flagged Not a Focus Stack from Loupe HUD"
                    )
                } label: {
                    Label("Not a Stack", systemImage: "arrow.uturn.backward.circle")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Flag misclassified focus stack and convert to Burst")

                Button {
                    controller.startFocusStackMerge(group: group, state: state)
                } label: {
                    Label("Merge Stack", systemImage: "square.3.layers.3d")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(includedCount < 2)
                .help("Align and fuse included focus slices on Metal")
            }
        }
    }

    // MARK: - Panorama HUD Controls

    @ViewBuilder
    private func panoramaControls(for group: PhotoGroup) -> some View {
        let stitchedResult = state.panoramaResults[group.id]

        HStack(spacing: 10) {
            Label {
                Text("Panorama · \(group.count) frames")
                    .font(.caption.monospacedDigit().weight(.medium))
            } icon: {
                Image(systemName: "pano")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Divider().frame(height: 14)

            if controller.isStitchingPanorama && controller.activePanoramaGroupID == group.id {
                HStack(spacing: 6) {
                    ProgressView(value: controller.panoramaProgress)
                        .progressViewStyle(.linear)
                        .frame(width: 68)
                    Text(controller.panoramaStageLabel)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Button("Cancel") {
                        controller.cancelPanoramaStitch(state: state)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            } else {
                Menu {
                    Picker("Projection", selection: Binding(
                        get: { controller.panoramaProjection },
                        set: { controller.panoramaProjection = $0 }
                    )) {
                        ForEach(PanoramaProjection.allCases) { proj in
                            Text(proj.rawValue).tag(proj)
                        }
                    }
                } label: {
                    Text(controller.panoramaProjection.rawValue)
                        .font(.caption.weight(.medium))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Geometric panorama projection")

                HStack(spacing: 5) {
                    Text("Horizon")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .onTapGesture(count: 2) {
                            controller.horizonAngleDegrees = 0.0
                        }
                    Slider(
                        value: Binding(
                            get: { controller.horizonAngleDegrees },
                            set: { controller.horizonAngleDegrees = $0 }
                        ),
                        in: -10.0...10.0,
                        step: 0.5
                    )
                    .controlSize(.mini)
                    .frame(width: 72)
                    .accessibilityLabel("Panorama horizon angle")
                    Text(String(format: "%+.1f°", controller.horizonAngleDegrees))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 38, alignment: .trailing)
                        .onTapGesture(count: 2) {
                            controller.horizonAngleDegrees = 0.0
                        }
                }
                .help("Adjust horizon leveling (-10° to +10°; double-click to reset)")

                Toggle(isOn: Binding(
                    get: { controller.panoramaAutoCrop },
                    set: { controller.panoramaAutoCrop = $0 }
                )) {
                    Text("Auto-Crop")
                        .font(.caption)
                }
                .toggleStyle(.checkbox)
                .controlSize(.small)

                if stitchedResult != nil {
                    Button {
                        controller.toggleMergedOverlayVisibility(for: group.id)
                    } label: {
                        Image(
                            systemName: controller.isShowingMergedOverlay(for: group.id, state: state)
                                ? "eye.fill"
                                : "eye.slash"
                        )
                        .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help(
                        controller.isShowingMergedOverlay(for: group.id, state: state)
                            ? "Temporarily view source frames"
                            : "Show stitched panorama"
                    )
                    .accessibilityLabel(
                        controller.isShowingMergedOverlay(for: group.id, state: state)
                            ? "Hide stitched panorama preview"
                            : "Show stitched panorama preview"
                    )
                }

                Button {
                    state.flagGroupMisclassification(
                        group,
                        correctedKind: .burst,
                        note: "Flagged Not a Panorama from Loupe HUD"
                    )
                } label: {
                    Label("Not a Pano", systemImage: "arrow.uturn.backward.circle")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Flag misclassified panorama and convert to Burst")

                Button {
                    controller.startPanoramaStitch(group: group, state: state)
                } label: {
                    Label(stitchedResult == nil ? "Stitch" : "Re-Stitch", systemImage: "pano.fill")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .help("Stitch panorama sweep on Metal")
            }
        }
    }

    // MARK: - Burst / Multi-Frame Controls

    private func multiFrameBurstControls(for group: PhotoGroup) -> some View {
        HStack(spacing: 10) {
            Label {
                Text("\(group.kind.displayName) · \(group.count) frames")
                    .font(.caption.monospacedDigit().weight(.medium))
            } icon: {
                Image(systemName: group.kind.systemImage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Divider().frame(height: 14)

            Button {
                state.isCompareModeActive.toggle()
                if state.isCompareModeActive {
                    state.workspaceMode = .loupe
                }
            } label: {
                Label("Compare", systemImage: "rectangle.split.2x1")
                    .font(.caption.weight(.medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("Toggle 2-Up Synced 100% Compare (C)")
        }
    }

    // MARK: - Trailing Reclassify & Split Quick Menu

    private func groupActionsMenu(for group: PhotoGroup) -> some View {
        let canSplit: Bool = {
            guard let selectedID = state.selectedAssetID,
                  let idx = group.assetIDs.firstIndex(of: selectedID) else {
                return false
            }
            return idx > 0
        }()
        let canMergeWithNext: Bool = {
            guard let idx = state.groupIndex(forID: group.id) else {
                return false
            }
            return idx + 1 < state.groups.count
        }()

        return Menu {
            Menu("Reclassify Group As") {
                Button {
                    controller.reclassifyGroup(group, to: .burst, state: state)
                } label: {
                    Label("Burst", systemImage: GroupKind.burst.systemImage)
                }
                .disabled(group.kind == .burst)

                Button {
                    controller.reclassifyGroup(group, to: .focusBracket, state: state)
                } label: {
                    Label("Focus Stack", systemImage: GroupKind.focusBracket.systemImage)
                }
                .disabled(group.kind == .focusBracket)

                Button {
                    controller.reclassifyGroup(group, to: .panorama, state: state)
                } label: {
                    Label("Panorama", systemImage: GroupKind.panorama.systemImage)
                }
                .disabled(group.kind == .panorama)
            }

            if state.groupCount(for: .panoramas) > 0 {
                Button {
                    state.convertAllPanoramasInViewToBursts()
                } label: {
                    Label("Convert All Panoramas in View to Bursts", systemImage: "arrow.uturn.backward.circle")
                }
            }

            Divider()

            Button {
                if let selectedID = state.selectedAssetID {
                    controller.splitGroup(group, beforeAssetID: selectedID, state: state)
                }
            } label: {
                Label("Split Group Here", systemImage: "scissors")
            }
            .disabled(!canSplit)

            Button {
                controller.mergeWithNextGroup(group, state: state)
            } label: {
                Label("Merge with Next Group", systemImage: "rectangle.stack.badge.plus")
            }
            .disabled(!canMergeWithNext)
        } label: {
            Image(systemName: "ellipsis")
                .font(.caption.weight(.semibold))
                .frame(width: 22, height: 18)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Reclassify or split group")
        .accessibilityLabel("Group actions")
    }
}

/// Companion canvas overlay rendering merged `FocusStackResult` (Result, interactive Before/After
/// Split wipe, and Focus Coverage Map) or stitched `PanoramaResult` over the Loupe canvas.
public struct MergedMasterCanvasOverlay: View {
    @Bindable var state: KestrelAppState
    private let controller: ContextualWorkflowController

    /// Creates the merged-master canvas overlay synchronized with `ContextualGroupWorkflowHUD`.
    ///
    /// Args:
    ///   state: Shared `@MainActor` `KestrelAppState` coordinator.
    public init(state: KestrelAppState) {
        self.state = state
        self.controller = ContextualWorkflowController.shared(for: state)
    }

    public var body: some View {
        if let groupID = state.selectedGroupID,
           controller.isShowingMergedOverlay(for: groupID, state: state) {
            if let focusResult = state.focusStackResults[groupID] {
                focusStackOverlay(result: focusResult)
            } else if let panoResult = state.panoramaResults[groupID] {
                panoramaOverlay(result: panoResult)
            }
        }
    }

    // MARK: - Focus Stack Result / Split / Coverage Map

    @ViewBuilder
    private func focusStackOverlay(result: FocusStackResult) -> some View {
        ZStack {
            Color(red: 0.118, green: 0.118, blue: 0.125)

            switch controller.focusPreviewMode {
            case .result:
                zoomableImage(result.fusedImage, accessibilityLabel: "Merged focus stack result")

            case .coverageMap:
                ZStack(alignment: .topLeading) {
                    zoomableImage(
                        result.coverageMapImage ?? result.fusedImage,
                        accessibilityLabel: "Focus stack source slice coverage map"
                    )
                    Text("Source Coverage Map · \(result.fusedSliceCount) slices")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(14)
                }

            case .split:
                let beforeImage = result.referencePreviewImage
                    ?? state.activeFallbackImage
                    ?? state.selectedAssetID.flatMap { state.thumbnails[$0] }
                    ?? result.fusedImage
                interactiveSplitView(before: beforeImage, after: result.fusedImage)
            }
        }
        .environment(\.colorScheme, .dark)
    }

    private func interactiveSplitView(before: CGImage, after: CGImage) -> some View {
        GeometryReader { geo in
            let width = max(geo.size.width, 1)
            let clamped = max(0.05, min(0.95, controller.splitPosition))
            let dividerX = width * clamped

            ZStack {
                zoomableImage(after, accessibilityLabel: "Merged focus stack (after)")

                zoomableImage(before, accessibilityLabel: "Reference slice (before)")
                    .mask(alignment: .leading) {
                        Rectangle()
                            .frame(width: dividerX, height: geo.size.height)
                    }

                // Vertical split hairline & interactive drag handle.
                Rectangle()
                    .fill(Color.white.opacity(0.9))
                    .frame(width: 1.5, height: geo.size.height)
                    .shadow(color: .black.opacity(0.55), radius: 3)
                    .position(x: dividerX, y: geo.size.height / 2)
                    .allowsHitTesting(false)

                ZStack {
                    Circle()
                        .fill(.ultraThinMaterial)
                        .frame(width: 30, height: 30)
                        .overlay(
                            Circle()
                                .strokeBorder(Color.white.opacity(0.75), lineWidth: 1.25)
                        )
                        .shadow(color: .black.opacity(0.4), radius: 6, y: 2)
                    Image(systemName: "arrow.left.and.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                }
                .position(x: dividerX, y: geo.size.height / 2)
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            controller.splitPosition = max(0.05, min(0.95, value.location.x / width))
                        }
                )
                .accessibilityLabel("Before and after split divider")
                .accessibilityValue("\(Int((clamped * 100).rounded())) percent")

                VStack {
                    HStack {
                        Text("Original")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(.ultraThinMaterial, in: Capsule())
                        Spacer()
                        Text("Merged")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                    .padding(14)
                    Spacer()
                }
                .allowsHitTesting(false)
            }
        }
    }

    // MARK: - Stitched Panorama Result

    private func panoramaOverlay(result: PanoramaResult) -> some View {
        ZStack(alignment: .topLeading) {
            Color(red: 0.118, green: 0.118, blue: 0.125)
            zoomableImage(
                result.stitchedImage,
                accessibilityLabel: "Stitched \(result.resolvedProjection.rawValue) panorama"
            )
            Text("\(result.resolvedProjection.rawValue) · \(result.pixelWidth) × \(result.pixelHeight)")
                .font(.caption.monospacedDigit().weight(.medium))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.ultraThinMaterial, in: Capsule())
                .padding(14)
        }
        .environment(\.colorScheme, .dark)
    }

    private func zoomableImage(_ cgImage: CGImage, accessibilityLabel: String) -> some View {
        GeometryReader { geo in
            let viewW = max(geo.size.width, 1)
            let viewH = max(geo.size.height, 1)

            Image(decorative: cgImage, scale: 1.0)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .scaleEffect(CGFloat(state.zoomScale))
                .offset(
                    x: CGFloat(state.panOffset.x) * viewW * 0.5,
                    y: CGFloat(-state.panOffset.y) * viewH * 0.5
                )
                .frame(width: geo.size.width, height: geo.size.height)
                .clipped()
                .contentShape(Rectangle())
                .onTapGesture(count: 2) {
                    state.toggleZoom100()
                }
                .gesture(
                    dragPanGesture(viewportSize: geo.size),
                    including: state.zoomScale > 1.01 ? .all : .none
                )
                .simultaneousGesture(pinchZoomGesture)
                .accessibilityLabel(accessibilityLabel)
        }
    }

    private var pinchZoomGesture: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                let baseZoom = controller.pinchStartZoomScale ?? state.zoomScale
                if controller.pinchStartZoomScale == nil {
                    controller.pinchStartZoomScale = baseZoom
                }
                let clampedZoom = max(1.0, min(16.0, baseZoom * Float(value.magnification)))
                state.zoomScale = clampedZoom

                let maxPan = max(0.0, clampedZoom - 1.0)
                if maxPan <= 0.001 {
                    state.panOffset = .zero
                } else {
                    state.panOffset = SIMD2<Float>(
                        max(-maxPan, min(maxPan, state.panOffset.x)),
                        max(-maxPan, min(maxPan, state.panOffset.y))
                    )
                }
            }
            .onEnded { _ in
                controller.pinchStartZoomScale = nil
            }
    }

    private func dragPanGesture(viewportSize: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 2)
            .onChanged { value in
                guard state.zoomScale > 1.01 else { return }
                let basePan = controller.dragStartPanOffset ?? state.panOffset
                if controller.dragStartPanOffset == nil {
                    controller.dragStartPanOffset = basePan
                }
                let halfW = max(Float(viewportSize.width) * 0.5, 1.0)
                let halfH = max(Float(viewportSize.height) * 0.5, 1.0)
                let deltaX = Float(value.translation.width) / halfW
                let deltaY = Float(-value.translation.height) / halfH
                let maxPan = max(0.0, state.zoomScale - 1.0)

                state.panOffset = SIMD2<Float>(
                    max(-maxPan, min(maxPan, basePan.x + deltaX)),
                    max(-maxPan, min(maxPan, basePan.y + deltaY))
                )
            }
            .onEnded { _ in
                controller.dragStartPanOffset = nil
            }
    }
}
