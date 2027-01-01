import AppKit
import CoreGraphics
import Foundation
import KestrelCore
import SwiftUI
import os
import simd

/// Category of background image-fusion operation managed by `ContextualWorkflowController`.
///
/// Designed per Apple's Human Interface Guidelines (https://developer.apple.com/design/human-interface-guidelines)
/// to surface calm, recognizable iconography and terminology across the Loupe HUD and toolbar queue.
public enum MergeJobKind: String, Equatable, Sendable {
    case focusStack = "Focus Stack"
    case panorama = "Panorama"

    /// SF Symbol name representing this merge operation kind.
    public var systemImage: String {
        switch self {
        case .focusStack: return "camera.metering.multispot"
        case .panorama: return "pano.fill"
        }
    }
}

/// Lifecycle state of an individual queued, active, completed, or failed background merge job.
public enum MergeJobState: Equatable, Sendable {
    case queued
    case running(stage: String, progress: Double)
    case completed(summary: String)
    case failed(message: String)

    /// Whether the job is currently executing or waiting in the sequential queue.
    public var isActiveOrQueued: Bool {
        switch self {
        case .queued, .running: return true
        case .completed, .failed: return false
        }
    }
}

/// Immutable-snapshot job descriptor tracked by `ContextualWorkflowController`'s sequential merge queue.
///
/// Captures group identity, slice/frame count, start time, and smoothed ETA so merges continue
/// undisturbed while the user navigates Gallery, Insights, filters, or other Apple Photos albums.
public struct BackgroundMergeJob: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let kind: MergeJobKind
    public let groupID: String
    public let primaryAssetID: String?
    public let title: String
    public let itemCount: Int
    public let enqueuedAt: Date
    public var startedAt: Date?
    public var estimatedSecondsRemaining: Double?
    public var state: MergeJobState

    /// Creates a `BackgroundMergeJob` record.
    ///
    /// Args:
    ///   id: Unique identifier for this job instance.
    ///   kind: Operation kind (`.focusStack` or `.panorama`).
    ///   groupID: Owning `PhotoGroup.id` at enqueue time.
    ///   primaryAssetID: Optional primary `PhotoAsset.id` fallback if groups re-partition.
    ///   title: User-facing title displayed in the background merges popover.
    ///   itemCount: Number of included slices or panorama frames captured in the job snapshot.
    ///   enqueuedAt: Timestamp when the job was added to the sequential queue.
    ///   startedAt: Timestamp when sequential execution began, or `nil` while queued.
    ///   estimatedSecondsRemaining: Rolling smoothed ETA in seconds, or `nil` before measurable.
    ///   state: Current `MergeJobState`.
    public init(
        id: UUID = UUID(),
        kind: MergeJobKind,
        groupID: String,
        primaryAssetID: String?,
        title: String,
        itemCount: Int,
        enqueuedAt: Date = Date(),
        startedAt: Date? = nil,
        estimatedSecondsRemaining: Double? = nil,
        state: MergeJobState
    ) {
        self.id = id
        self.kind = kind
        self.groupID = groupID
        self.primaryAssetID = primaryAssetID
        self.title = title
        self.itemCount = itemCount
        self.enqueuedAt = enqueuedAt
        self.startedAt = startedAt
        self.estimatedSecondsRemaining = estimatedSecondsRemaining
        self.state = state
    }

    /// Normalized completion fraction clamped to `0.0 ... 1.0`.
    public var progressFraction: Double {
        switch state {
        case .queued: return 0.0
        case let .running(_, p): return min(1.0, max(0.0, p))
        case .completed: return 1.0
        case .failed: return 0.0
        }
    }

    /// Concise human-readable status label for toolbar pills and popover rows.
    public var stageSummary: String {
        switch state {
        case .queued: return "Queued"
        case let .running(stage, _): return stage
        case let .completed(summary): return summary
        case let .failed(message): return message
        }
    }
}

/// Shared `@MainActor` observable controller coordinating `ContextualGroupWorkflowHUD`,
/// `MergedMasterCanvasOverlay`, and the sequential background Focus Stack / Panorama merge queue
/// without `@State` macros.
///
/// Follows Apple's Human Interface Guidelines (https://developer.apple.com/design/human-interface-guidelines):
/// executes heavy compute jobs sequentially off the main actor across workspace/filter/album
/// transitions, reports live smoothed ETAs and cancellation, and registers Undo/Redo for manual
/// group reclassification and splitting.
@MainActor
@Observable
public final class ContextualWorkflowController {
    private static let logger = Logger(subsystem: "com.nekrutnikolai.kestrel", category: "ContextualWorkflow")
    private static let store = NSMapTable<KestrelAppState, ContextualWorkflowController>.weakToStrongObjects()

    private enum MergeJobPayload: Sendable {
        case focusStack(FocusStackRequest)
        case panorama(PanoramaRequest)
    }

    private let maxFinishedJobHistory = 16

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

    // MARK: - Sequential Background Merge Queue State

    /// Ordered list of queued, running, and recently finished background merge jobs.
    public private(set) var jobs: [BackgroundMergeJob] = []

    /// Currently executing background merge job, if any.
    public var activeJob: BackgroundMergeJob? {
        jobs.first {
            if case .running = $0.state { return true }
            return false
        }
    }

    /// Pending jobs waiting behind the currently executing merge job, in FIFO order.
    public var queuedJobs: [BackgroundMergeJob] {
        jobs.filter { $0.state == .queued }
    }

    /// Completed and failed background merge jobs, ordered newest-first.
    public var finishedJobs: [BackgroundMergeJob] {
        jobs
            .filter { !$0.state.isActiveOrQueued }
            .sorted { lhs, rhs in
                let leftSeq = completionSequenceByJobID[lhs.id] ?? 0
                let rightSeq = completionSequenceByJobID[rhs.id] ?? 0
                if leftSeq != rightSeq {
                    return leftSeq > rightSeq
                }
                return lhs.enqueuedAt > rhs.enqueuedAt
            }
    }

    /// Number of merge jobs waiting in the queue behind any active job.
    public var queuedJobCount: Int { queuedJobs.count }

    /// Whether at least one merge job is currently running or queued.
    public var hasActiveOrQueuedJobs: Bool { activeJob != nil || !queuedJobs.isEmpty }

    /// Whether the quiet toolbar background-merge status pill should be visible.
    public var hasVisibleToolbarPill: Bool { hasActiveOrQueuedJobs || !finishedJobs.isEmpty }

    /// Human-readable rolling ETA for the currently active job (e.g., `"~24s left"`), or `nil`
    /// until enough progress has elapsed for a stable estimate.
    public var formattedActiveETA: String? {
        guard let remaining = activeJob?.estimatedSecondsRemaining,
              remaining.isFinite,
              remaining >= 0 else {
            return nil
        }
        if remaining < 5.0 {
            return "< 5s left"
        }
        let roundedSeconds = Int(remaining.rounded())
        if roundedSeconds < 60 {
            return "~\(roundedSeconds)s left"
        }
        let minutes = roundedSeconds / 60
        let secs = roundedSeconds % 60
        if secs == 0 {
            return "~\(minutes)m left"
        }
        return "~\(minutes)m \(secs)s left"
    }

    /// Concise status string rendered inside the toolbar background-merge pill.
    public var toolbarStatusText: String {
        if let active = activeJob {
            let verb = active.kind == .focusStack
                ? "Stacking \(active.itemCount)"
                : "Stitching \(active.itemCount)"
            let percent = "\(Int((active.progressFraction * 100.0).rounded()))%"
            if queuedJobCount > 0 {
                return "\(verb) · \(percent) · +\(queuedJobCount)"
            }
            if let eta = formattedActiveETA {
                return "\(verb) · \(percent) · \(eta)"
            }
            return "\(verb) · \(percent)"
        }
        if let nextQueued = queuedJobs.first {
            return "Starting \(nextQueued.kind.rawValue)…"
        }
        let completedCount = finishedJobs.reduce(into: 0) { count, job in
            if case .completed = job.state {
                count += 1
            }
        }
        if completedCount > 0 {
            return "\(completedCount) Merged"
        }
        return "Merge Failed"
    }

    // MARK: - Focus Stack Preview & Task State

    /// Per-group snapshot of panorama geometry controls (`Projection`, `Horizon`, `Auto-Crop`,
    /// `Boundary Warp`) preserved independently when navigating across panorama groups.
    public struct PanoramaAdjustSettings: Equatable, Sendable {
        public var projection: PanoramaProjection = .auto
        public var horizonAngleDegrees: Double = 0.0
        public var autoCrop: Bool = true
        public var boundaryWarp: Double = 0.0

        public static let `default` = PanoramaAdjustSettings()

        public var hasCustomValues: Bool {
            projection != .auto
                || abs(horizonAngleDegrees) > 0.05
                || !autoCrop
                || boundaryWarp > 0.005
        }
    }

    /// Selected Metal focus-fusion algorithm (`.natural` Guided Depth Map vs `.detailed` Linear Pyramid).
    ///
    /// Exposed in `ContextualGroupWorkflowHUD` per Apple's Human Interface Guidelines
    /// (https://developer.apple.com/design/human-interface-guidelines) as a compact two-segment control.
    public var focusStackMode: FocusStackMode = .detailed
    /// Currently active focus-stack group or exported-master key used by the compatibility
    /// `focusPreviewMode` computed property.
    public var activeFocusPreviewGroupID: String?
    /// Fallback preview mode when no explicit per-group override has been set.
    var defaultFocusPreviewMode: FocusStackPreviewMode = .result
    /// Per-group (and per-exported-master) canvas inspection modes preserving each focus stack's
    /// chosen `.result`, `.split`, or `.coverageMap` view independently when switching groups.
    public var focusPreviewModeByGroupID: [String: FocusStackPreviewMode] = [:]
    /// Compatibility accessor backed by `focusPreviewModeByGroupID[activeFocusPreviewGroupID]`.
    public var focusPreviewMode: FocusStackPreviewMode {
        get {
            if let key = activeFocusPreviewGroupID,
               let override = focusPreviewModeByGroupID[key] {
                return override
            }
            return defaultFocusPreviewMode
        }
        set {
            defaultFocusPreviewMode = newValue
            if let key = activeFocusPreviewGroupID {
                focusPreviewModeByGroupID[key] = newValue
            }
        }
    }

    /// Returns the active focus-stack preview mode for the specified group or exported master key.
    ///
    /// Args:
    ///   key: Originating `PhotoGroup.id` or exported `MergedMasterRecord.masterID`.
    ///
    /// Returns:
    ///   The resolved `FocusStackPreviewMode` (`.result` by default).
    public func focusPreviewMode(for key: String) -> FocusStackPreviewMode {
        focusPreviewModeByGroupID[key] ?? defaultFocusPreviewMode
    }

    /// Updates the focus-stack preview mode for a specific group or exported master key without
    /// clobbering other groups' selections.
    ///
    /// Args:
    ///   mode: Desired `FocusStackPreviewMode`.
    ///   key: Originating `PhotoGroup.id` or exported `MergedMasterRecord.masterID`.
    public func setFocusPreviewMode(_ mode: FocusStackPreviewMode, for key: String) {
        focusPreviewModeByGroupID[key] = mode
    }

    public var splitPosition: Double = 0.5
    public var hiddenMergedGroupIDs: Set<String> = []
    public var isMergingFocusStack: Bool = false
    public var activeFocusGroupID: String?
    public var focusStackStageLabel: String = ""
    public var focusStackProgress: Double = 0.0

    // MARK: - Panorama Controls & Task State

    /// Currently active panorama group ID used by the compatibility geometry computed properties.
    public var activePanoramaAdjustGroupID: String?
    /// Default geometry settings used when no per-group override has been recorded yet.
    var defaultPanoramaAdjustSettings: PanoramaAdjustSettings = .default
    /// Per-group panorama geometry settings preserved independently across group navigation.
    public var panoramaAdjustSettingsByGroupID: [String: PanoramaAdjustSettings] = [:]

    /// Returns the panorama geometry settings for `groupID`, defaulting to `.default`.
    ///
    /// Args:
    ///   groupID: Originating panorama `PhotoGroup.id`.
    ///
    /// Returns:
    ///   The resolved `PanoramaAdjustSettings`.
    public func panoramaAdjustSettings(for groupID: String) -> PanoramaAdjustSettings {
        panoramaAdjustSettingsByGroupID[groupID] ?? defaultPanoramaAdjustSettings
    }

    /// Stores updated panorama geometry settings for `groupID`.
    ///
    /// Args:
    ///   settings: Updated `PanoramaAdjustSettings`.
    ///   groupID: Originating panorama `PhotoGroup.id`.
    public func setPanoramaAdjustSettings(_ settings: PanoramaAdjustSettings, for groupID: String) {
        panoramaAdjustSettingsByGroupID[groupID] = settings
    }

    public var panoramaProjection: PanoramaProjection {
        get {
            if let key = activePanoramaAdjustGroupID,
               let stored = panoramaAdjustSettingsByGroupID[key] {
                return stored.projection
            }
            return defaultPanoramaAdjustSettings.projection
        }
        set {
            if let key = activePanoramaAdjustGroupID {
                var current = panoramaAdjustSettings(for: key)
                current.projection = newValue
                panoramaAdjustSettingsByGroupID[key] = current
            } else {
                defaultPanoramaAdjustSettings.projection = newValue
            }
        }
    }

    public var horizonAngleDegrees: Double {
        get {
            if let key = activePanoramaAdjustGroupID,
               let stored = panoramaAdjustSettingsByGroupID[key] {
                return stored.horizonAngleDegrees
            }
            return defaultPanoramaAdjustSettings.horizonAngleDegrees
        }
        set {
            if let key = activePanoramaAdjustGroupID {
                var current = panoramaAdjustSettings(for: key)
                current.horizonAngleDegrees = newValue
                panoramaAdjustSettingsByGroupID[key] = current
            } else {
                defaultPanoramaAdjustSettings.horizonAngleDegrees = newValue
            }
        }
    }

    public var panoramaAutoCrop: Bool {
        get {
            if let key = activePanoramaAdjustGroupID,
               let stored = panoramaAdjustSettingsByGroupID[key] {
                return stored.autoCrop
            }
            return defaultPanoramaAdjustSettings.autoCrop
        }
        set {
            if let key = activePanoramaAdjustGroupID {
                var current = panoramaAdjustSettings(for: key)
                current.autoCrop = newValue
                panoramaAdjustSettingsByGroupID[key] = current
            } else {
                defaultPanoramaAdjustSettings.autoCrop = newValue
            }
        }
    }

    /// Content-preserving boundary warp strength in `0.0 ... 1.0` (`0% ... 100%`) that smoothly
    /// pulls curved panorama borders toward the rectangular frame without cropping.
    public var panoramaBoundaryWarp: Double {
        get {
            if let key = activePanoramaAdjustGroupID,
               let stored = panoramaAdjustSettingsByGroupID[key] {
                return stored.boundaryWarp
            }
            return defaultPanoramaAdjustSettings.boundaryWarp
        }
        set {
            if let key = activePanoramaAdjustGroupID {
                var current = panoramaAdjustSettings(for: key)
                current.boundaryWarp = newValue
                panoramaAdjustSettingsByGroupID[key] = current
            } else {
                defaultPanoramaAdjustSettings.boundaryWarp = newValue
            }
        }
    }

    /// Active canvas inspection mode fallback for stitched panoramas (`.result` vs `.alignmentMap`).
    ///
    /// Kept as a global fallback alongside `panoramaPreviewModeByGroupID` so programmatic callers
    /// and verification tests setting `panoramaPreviewMode` directly continue to drive the HUD
    /// immediately per Apple's Human Interface Guidelines
    /// (https://developer.apple.com/design/human-interface-guidelines).
    public var panoramaPreviewMode: PanoramaPreviewMode = .result
    /// Per-group (and per-exported-master) canvas inspection modes preserving each panorama's
    /// chosen `.result` vs `.alignmentMap` view independently when switching groups.
    public var panoramaPreviewModeByGroupID: [String: PanoramaPreviewMode] = [:]

    /// Returns the active canvas inspection mode for the specified group or exported master key.
    ///
    /// Falls back to `panoramaPreviewMode` when no explicit per-key override has been recorded,
    /// preserving each panorama group's inspection mode across navigation per Apple's Human
    /// Interface Guidelines (https://developer.apple.com/design/human-interface-guidelines).
    ///
    /// Args:
    ///   key: Originating `PhotoGroup.id` or exported `MergedMasterRecord.masterID`.
    ///
    /// Returns:
    ///   The resolved `PanoramaPreviewMode` (`.result` by default).
    public func panoramaPreviewMode(for key: String) -> PanoramaPreviewMode {
        panoramaPreviewModeByGroupID[key] ?? panoramaPreviewMode
    }

    /// Updates the canvas inspection mode for a specific group or exported master key without
    /// clobbering other groups' selections.
    ///
    /// Follows Apple's Human Interface Guidelines
    /// (https://developer.apple.com/design/human-interface-guidelines).
    ///
    /// Args:
    ///   mode: Desired `PanoramaPreviewMode` (`.result` or `.alignmentMap`).
    ///   key: Originating `PhotoGroup.id` or exported `MergedMasterRecord.masterID`.
    public func setPanoramaPreviewMode(_ mode: PanoramaPreviewMode, for key: String) {
        panoramaPreviewModeByGroupID[key] = mode
    }
    /// Whether the compact Panorama Geometry & Warp tuning popover is currently presented.
    public var isPanoramaAdjustPopoverPresented: Bool = false
    /// Whether the confirmation dialog for bulk panorama-to-burst conversion is presented.
    public var isConvertAllPanoramasConfirmPresented: Bool = false
    @ObservationIgnored private var isSplitDividerCursorPushed: Bool = false

    func updateSplitDividerHoverCursor(hovering: Bool) {
        if hovering && !isSplitDividerCursorPushed {
            isSplitDividerCursorPushed = true
            NSCursor.resizeLeftRight.push()
        } else if !hovering && isSplitDividerCursorPushed {
            isSplitDividerCursorPushed = false
            NSCursor.pop()
        }
    }
    public var isStitchingPanorama: Bool = false
    public var activePanoramaGroupID: String?
    public var panoramaStageLabel: String = ""
    public var panoramaProgress: Double = 0.0
    /// Whether completed Focus Stack and Panorama merges automatically save non-destructively to
    /// `"Kestrel Masters"` (Apple Photos album or local shoot subfolder) immediately on completion.
    ///
    /// Enabled by default per Apple's Human Interface Guidelines
    /// (https://developer.apple.com/design/human-interface-guidelines) so generated masters are
    /// always preserved without manual extra steps.
    public var autoSaveMergedMasters: Bool = true
    /// Group IDs currently saving their merged master directly to Apple Photos or disk from the HUD.
    public var savingMasterGroupIDs: Set<String> = []
    /// Group IDs whose current merged master has been saved to Apple Photos or disk.
    public var savedMasterGroupIDs: Set<String> = []

    /// Whether any panorama projection, horizon, auto-crop, or boundary-warp control differs from defaults.
    public var hasCustomPanoramaGeometry: Bool {
        panoramaProjection != .auto
            || abs(horizonAngleDegrees) > 0.05
            || !panoramaAutoCrop
            || panoramaBoundaryWarp > 0.005
    }

    /// Restores all panorama geometric controls (`Projection`, `Horizon`, `Auto-Crop`, `Boundary Warp`) to defaults.
    public func resetPanoramaGeometry(for groupID: String? = nil) {
        if let targetID = groupID ?? activePanoramaAdjustGroupID {
            panoramaAdjustSettingsByGroupID[targetID] = .default
        } else {
            defaultPanoramaAdjustSettings = .default
        }
    }

    @ObservationIgnored private var activeWorkerTask: Task<Void, Never>?
    @ObservationIgnored private var activeWorkerJobID: UUID?
    @ObservationIgnored private var queuedPayloads: [UUID: MergeJobPayload] = [:]
    @ObservationIgnored private var completionSequenceByJobID: [UUID: UInt64] = [:]
    @ObservationIgnored private var nextCompletionSequence: UInt64 = 0

    /// Returns any `.running` or `.queued` background merge job associated with `groupID`.
    ///
    /// Args:
    ///   groupID: Target `PhotoGroup.id`.
    ///
    /// Returns:
    ///   The active or queued `BackgroundMergeJob` for `groupID`, or `nil` if none exists.
    public func activeOrQueuedJob(forGroupID groupID: String) -> BackgroundMergeJob? {
        jobs.first { $0.groupID == groupID && $0.state.isActiveOrQueued }
    }

    /// Cancels a single queued or currently running background merge job by identifier.
    ///
    /// If the cancelled job was running, the underlying async task is cancelled immediately and
    /// the next queued job (if any) is pumped automatically.
    ///
    /// Args:
    ///   id: Target `BackgroundMergeJob.id` to cancel.
    ///   state: Shared `KestrelAppState` coordinator.
    public func cancelJob(id: UUID, state: KestrelAppState) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        let job = jobs[index]
        switch job.state {
        case .queued:
            jobs.remove(at: index)
            queuedPayloads.removeValue(forKey: id)
        case .running:
            jobs.remove(at: index)
            queuedPayloads.removeValue(forKey: id)
            let taskToCancel = activeWorkerTask
            activeWorkerJobID = nil
            activeWorkerTask = nil
            syncLegacyActiveState(for: nil)
            taskToCancel?.cancel()
            pumpQueueIfNeeded(state: state)
        case .completed, .failed:
            break
        }
    }

    /// Cancels any currently running merge job and clears all pending queued jobs while preserving
    /// completed/failed history entries.
    ///
    /// Args:
    ///   state: Shared `KestrelAppState` coordinator.
    public func cancelAllActiveAndQueuedJobs(state: KestrelAppState) {
        _ = state
        let taskToCancel = activeWorkerTask
        activeWorkerJobID = nil
        activeWorkerTask = nil
        queuedPayloads.removeAll()
        jobs.removeAll { $0.state.isActiveOrQueued }
        syncLegacyActiveState(for: nil)
        taskToCancel?.cancel()
    }

    /// Removes all `.completed` and `.failed` jobs from the background merge history.
    public func clearFinishedJobs() {
        let removedIDs = Set(jobs.filter { !$0.state.isActiveOrQueued }.map(\.id))
        jobs.removeAll { !$0.state.isActiveOrQueued }
        for id in removedIDs {
            completionSequenceByJobID.removeValue(forKey: id)
        }
    }

    /// Cancels all in-flight and queued focus-stack and panorama tasks and clears transient overlay state.
    ///
    /// Args:
    ///   state: Shared `KestrelAppState` coordinator.
    public func cancelAllOperations(state: KestrelAppState) {
        cancelAllActiveAndQueuedJobs(state: state)
        clearFinishedJobs()
        hiddenMergedGroupIDs.removeAll()
        focusPreviewModeByGroupID.removeAll()
        panoramaPreviewModeByGroupID.removeAll()
        panoramaAdjustSettingsByGroupID.removeAll()
        savingMasterGroupIDs.removeAll()
        savedMasterGroupIDs.removeAll()
        isPanoramaAdjustPopoverPresented = false
        isConvertAllPanoramasConfirmPresented = false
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

    /// Enqueues `state.services.focusStacker.mergeFocusStack` on the sequential background merge
    /// queue using an immutable snapshot of the group's current `PhotoAsset` slices.
    ///
    /// Args:
    ///   group: Active focus-bracket `PhotoGroup`.
    ///   state: Shared `KestrelAppState` coordinator.
    public func startFocusStackMerge(group: PhotoGroup, state: KestrelAppState) {
        let assetLookup = state.assetsByIDSnapshot
        let memberAssets = group.assetIDs.compactMap { assetLookup[$0] }
        let excluded = state.excludedFocusSliceIDs[group.id] ?? []
        let includedCount = memberAssets.count - memberAssets.filter { excluded.contains($0.id) }.count

        guard includedCount >= 2 else {
            state.errorMessage = "Include at least 2 slices to merge a focus stack."
            return
        }

        let request = FocusStackRequest(
            groupID: group.id,
            assets: memberAssets,
            excludedAssetIDs: excluded,
            referenceAssetID: group.primaryAssetID,
            mode: focusStackMode
        )
        let primaryAsset = group.primaryAssetID.flatMap { assetLookup[$0] } ?? memberAssets.first
        let title = makeJobTitle(kind: .focusStack, primaryAsset: primaryAsset, itemCount: includedCount)

        enqueueJob(
            kind: .focusStack,
            group: group,
            title: title,
            itemCount: includedCount,
            payload: .focusStack(request),
            state: state
        )
    }

    /// Cancels the currently active focus-stack merge operation, if one is running.
    ///
    /// Args:
    ///   state: Shared `KestrelAppState` coordinator.
    public func cancelFocusStackMerge(state: KestrelAppState) {
        if let active = activeJob, active.kind == .focusStack {
            cancelJob(id: active.id, state: state)
        } else {
            isMergingFocusStack = false
            activeFocusGroupID = nil
        }
    }

    // MARK: - Panorama Actions

    /// Enqueues `state.services.panoramaStitcher.stitchPanorama` on the sequential background merge
    /// queue using an immutable snapshot of the group's current `PhotoAsset` frames.
    ///
    /// Args:
    ///   group: Active panorama `PhotoGroup`.
    ///   state: Shared `KestrelAppState` coordinator.
    public func startPanoramaStitch(group: PhotoGroup, state: KestrelAppState) {
        let assetLookup = state.assetsByIDSnapshot
        let memberAssets = group.assetIDs.compactMap { assetLookup[$0] }
        guard memberAssets.count >= 2 else {
            state.errorMessage = "A panorama requires at least 2 frames."
            return
        }

        let settings = panoramaAdjustSettings(for: group.id)
        let request = PanoramaRequest(
            groupID: group.id,
            assets: memberAssets,
            projection: settings.projection,
            horizonAngleDegrees: settings.horizonAngleDegrees,
            autoCrop: settings.autoCrop,
            boundaryWarp: settings.boundaryWarp
        )
        let primaryAsset = group.primaryAssetID.flatMap { assetLookup[$0] } ?? memberAssets.first
        let title = makeJobTitle(kind: .panorama, primaryAsset: primaryAsset, itemCount: memberAssets.count)

        enqueueJob(
            kind: .panorama,
            group: group,
            title: title,
            itemCount: memberAssets.count,
            payload: .panorama(request),
            state: state
        )
    }

    /// Cancels the currently active panorama stitching operation, if one is running.
    ///
    /// Args:
    ///   state: Shared `KestrelAppState` coordinator.
    public func cancelPanoramaStitch(state: KestrelAppState) {
        if let active = activeJob, active.kind == .panorama {
            cancelJob(id: active.id, state: state)
        } else {
            isStitchingPanorama = false
            activePanoramaGroupID = nil
        }
    }

    // MARK: - Sequential Background Queue Runner

    private func makeJobTitle(
        kind: MergeJobKind,
        primaryAsset: PhotoAsset?,
        itemCount: Int
    ) -> String {
        if let species = primaryAsset?.speciesLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
           !species.isEmpty {
            return species
        }
        if let filename = primaryAsset?.filename.trimmingCharacters(in: .whitespacesAndNewlines),
           !filename.isEmpty {
            return filename
        }
        return "\(kind.rawValue) (\(itemCount))"
    }

    private func enqueueJob(
        kind: MergeJobKind,
        group: PhotoGroup,
        title: String,
        itemCount: Int,
        payload: MergeJobPayload,
        state: KestrelAppState
    ) {
        // Ignore duplicate requests for a group that is currently executing.
        if let active = activeJob, active.groupID == group.id {
            return
        }

        // Replace payload in-place if the same group & kind is already waiting in the queue.
        if let existingIdx = jobs.firstIndex(where: {
            $0.groupID == group.id && $0.kind == kind && $0.state == .queued
        }) {
            let existingID = jobs[existingIdx].id
            queuedPayloads[existingID] = payload
            jobs[existingIdx] = BackgroundMergeJob(
                id: existingID,
                kind: kind,
                groupID: group.id,
                primaryAssetID: group.primaryAssetID,
                title: title,
                itemCount: itemCount,
                enqueuedAt: jobs[existingIdx].enqueuedAt,
                startedAt: nil,
                estimatedSecondsRemaining: nil,
                state: .queued
            )
            state.showTransientHUD("Queued \(kind.rawValue) (\(itemCount))")
            pumpQueueIfNeeded(state: state)
            return
        }

        // Remove any prior completed/failed history entry for this group before appending.
        let staleHistoryIDs = Set(
            jobs.filter { $0.groupID == group.id && !$0.state.isActiveOrQueued }.map(\.id)
        )
        if !staleHistoryIDs.isEmpty {
            jobs.removeAll { staleHistoryIDs.contains($0.id) }
            for id in staleHistoryIDs {
                completionSequenceByJobID.removeValue(forKey: id)
            }
        }
        pruneFinishedJobHistoryIfNeeded()

        let job = BackgroundMergeJob(
            id: UUID(),
            kind: kind,
            groupID: group.id,
            primaryAssetID: group.primaryAssetID,
            title: title,
            itemCount: itemCount,
            enqueuedAt: Date(),
            startedAt: nil,
            estimatedSecondsRemaining: nil,
            state: .queued
        )
        let anotherJobIsRunning = (activeJob != nil)
        queuedPayloads[job.id] = payload
        jobs.append(job)

        if anotherJobIsRunning {
            state.showTransientHUD("Queued \(kind.rawValue) (\(itemCount))")
        } else {
            pumpQueueIfNeeded(state: state)
        }
    }

    private func pumpQueueIfNeeded(state: KestrelAppState) {
        guard activeWorkerTask == nil, activeWorkerJobID == nil else { return }
        guard let nextIndex = jobs.firstIndex(where: { $0.state == .queued }) else {
            syncLegacyActiveState(for: nil)
            return
        }

        let jobSnapshot = jobs[nextIndex]
        guard let payload = queuedPayloads.removeValue(forKey: jobSnapshot.id) else {
            jobs.remove(at: nextIndex)
            pumpQueueIfNeeded(state: state)
            return
        }

        let startedAt = Date()
        let initialStage: String = {
            switch payload {
            case .focusStack: return FocusStackStage.decoding.rawValue
            case .panorama: return "Aligning Frames"
            }
        }()

        jobs[nextIndex].startedAt = startedAt
        jobs[nextIndex].estimatedSecondsRemaining = nil
        jobs[nextIndex].state = .running(stage: initialStage, progress: 0.0)
        activeWorkerJobID = jobSnapshot.id
        syncLegacyActiveState(for: jobs[nextIndex])

        let jobID = jobSnapshot.id
        let focusStacker = state.services.focusStacker
        let panoramaStitcher = state.services.panoramaStitcher

        activeWorkerTask = Task { [weak self] in
            guard let self else { return }
            do {
                switch payload {
                case let .focusStack(request):
                    let result = try await focusStacker.mergeFocusStack(request) { stage, progress in
                        Task { @MainActor [weak self] in
                            self?.updateRunningJob(
                                id: jobID,
                                stage: stage.rawValue,
                                progress: progress,
                                startedAt: startedAt
                            )
                        }
                    }
                    try Task.checkCancellation()
                    guard self.activeWorkerJobID == jobID else { return }

                    let targetGroupID = self.resolveTargetGroupID(for: jobSnapshot, in: state)
                    state.storeFocusStackResult(result, for: targetGroupID)
                    state.markMergedMasterUnsaved(for: targetGroupID)
                    var effectiveResult = result
                    let masterID = UUID().uuidString
                    if let persistedRecord = await MergedMasterArtifactStore.persistFocusStackArtifacts(
                        masterID: masterID,
                        groupID: targetGroupID,
                        sourceAssetIDs: request.assets.map(\.id),
                        result: result,
                        rootDirectory: state.artifactRootDirectory
                    ) {
                        let previewURL = persistedRecord.displayPreviewPath.map {
                            URL(fileURLWithPath: $0, isDirectory: false)
                        }
                        let coverageURL = persistedRecord.coverageMapPath.map {
                            URL(fileURLWithPath: $0, isDirectory: false)
                        }
                        let referenceURL: URL? = {
                            guard let anchor = persistedRecord.displayPreviewPath ?? persistedRecord.coverageMapPath else {
                                return nil
                            }
                            let candidate = URL(fileURLWithPath: anchor, isDirectory: false)
                                .deletingLastPathComponent()
                                .appendingPathComponent("reference.jpg", isDirectory: false)
                            return FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
                        }()
                        let updatedResult = result.withPersistedArtifacts(
                            coverageMapURL: coverageURL,
                            displayPreviewURL: previewURL,
                            referencePreviewURL: referenceURL
                        )
                        effectiveResult = updatedResult
                        state.storeFocusStackResult(updatedResult, for: targetGroupID)
                        state.recordPersistedMergedMaster(persistedRecord)
                    }
                    try Task.checkCancellation()
                    guard self.activeWorkerJobID == jobID else { return }

                    self.savedMasterGroupIDs.remove(targetGroupID)
                    self.savedMasterGroupIDs.remove(jobSnapshot.groupID)
                    state.savedMasterIdentifierByGroupID.removeValue(forKey: targetGroupID)
                    state.savedMasterIdentifierByGroupID.removeValue(forKey: jobSnapshot.groupID)
                    self.hiddenMergedGroupIDs.remove(targetGroupID)
                    self.hiddenMergedGroupIDs.remove(jobSnapshot.groupID)
                    self.setFocusPreviewMode(.result, for: targetGroupID)

                    let summary = "Merged \(effectiveResult.fusedSliceCount) Slices"
                    self.finishRunningJob(
                        id: jobID,
                        state: .completed(summary: summary)
                    )
                    if state.workspaceMode == .loupe && state.selectedGroupID == targetGroupID {
                        state.showTransientHUD(summary)
                    } else {
                        state.showCompletedMergeBanner(
                            groupID: targetGroupID,
                            primaryAssetID: jobSnapshot.primaryAssetID,
                            message: summary
                        )
                    }
                    if self.autoSaveMergedMasters {
                        let refAsset = request.referenceAssetID.flatMap { id in
                            request.assets.first(where: { $0.id == id })
                        } ?? request.assets.first
                        await self.performSaveMergedMaster(
                            groupID: targetGroupID,
                            groupAssetIDs: request.assets.map(\.id),
                            refAsset: refAsset,
                            focusResult: effectiveResult,
                            panoramaResult: nil,
                            isAutomatic: true,
                            state: state
                        )
                    }

                case let .panorama(request):
                    let result = try await panoramaStitcher.stitchPanorama(request) { stage, progress in
                        Task { @MainActor [weak self] in
                            self?.updateRunningJob(
                                id: jobID,
                                stage: stage,
                                progress: progress,
                                startedAt: startedAt
                            )
                        }
                    }
                    try Task.checkCancellation()
                    guard self.activeWorkerJobID == jobID else { return }

                    let targetGroupID = self.resolveTargetGroupID(for: jobSnapshot, in: state)
                    state.storePanoramaResult(result, for: targetGroupID)
                    state.markMergedMasterUnsaved(for: targetGroupID)
                    var effectiveResult = result
                    let masterID = UUID().uuidString
                    if let persistedRecord = await MergedMasterArtifactStore.persistPanoramaArtifacts(
                        masterID: masterID,
                        groupID: targetGroupID,
                        sourceAssetIDs: request.assets.map(\.id),
                        result: result,
                        rootDirectory: state.artifactRootDirectory
                    ) {
                        let updatedResult = result.withPersistedArtifacts(
                            tilePyramidURL: persistedRecord.tilePyramidDir.map {
                                URL(fileURLWithPath: $0, isDirectory: true)
                            },
                            alignmentMapURL: persistedRecord.alignmentMapPath.map {
                                URL(fileURLWithPath: $0, isDirectory: false)
                            }
                        )
                        effectiveResult = updatedResult
                        state.storePanoramaResult(updatedResult, for: targetGroupID)
                        state.recordPersistedPanorama(persistedRecord)
                    }
                    try Task.checkCancellation()
                    guard self.activeWorkerJobID == jobID else { return }

                    self.savedMasterGroupIDs.remove(targetGroupID)
                    self.savedMasterGroupIDs.remove(jobSnapshot.groupID)
                    state.savedMasterIdentifierByGroupID.removeValue(forKey: targetGroupID)
                    state.savedMasterIdentifierByGroupID.removeValue(forKey: jobSnapshot.groupID)
                    self.hiddenMergedGroupIDs.remove(targetGroupID)
                    self.hiddenMergedGroupIDs.remove(jobSnapshot.groupID)
                    if self.panoramaPreviewMode(for: targetGroupID) != .alignmentMap {
                        self.setPanoramaPreviewMode(.result, for: targetGroupID)
                    }

                    let summary = "Panorama (\(effectiveResult.resolvedProjection.rawValue))"
                    self.finishRunningJob(
                        id: jobID,
                        state: .completed(summary: summary)
                    )
                    if state.workspaceMode == .loupe && state.selectedGroupID == targetGroupID {
                        state.showTransientHUD("Panorama Stitched (\(effectiveResult.resolvedProjection.rawValue))")
                    } else {
                        state.showCompletedMergeBanner(
                            groupID: targetGroupID,
                            primaryAssetID: jobSnapshot.primaryAssetID,
                            message: summary
                        )
                    }
                    if self.autoSaveMergedMasters {
                        let refAsset = jobSnapshot.primaryAssetID.flatMap { id in
                            request.assets.first(where: { $0.id == id })
                        } ?? request.assets.first
                        await self.performSaveMergedMaster(
                            groupID: targetGroupID,
                            groupAssetIDs: request.assets.map(\.id),
                            refAsset: refAsset,
                            focusResult: nil,
                            panoramaResult: effectiveResult,
                            isAutomatic: true,
                            state: state
                        )
                    }
                }
                self.pumpQueueIfNeeded(state: state)
            } catch is CancellationError {
                guard self.activeWorkerJobID == jobID else { return }
                self.jobs.removeAll { $0.id == jobID }
                self.activeWorkerJobID = nil
                self.activeWorkerTask = nil
                self.syncLegacyActiveState(for: nil)
                self.pumpQueueIfNeeded(state: state)
            } catch {
                guard self.activeWorkerJobID == jobID else { return }
                let message = error.localizedDescription
                self.finishRunningJob(id: jobID, state: .failed(message: message))
                let targetGroupID = self.resolveTargetGroupID(for: jobSnapshot, in: state)
                if state.workspaceMode == .loupe && state.selectedGroupID == targetGroupID {
                    let prefix = jobSnapshot.kind == .focusStack ? "Focus stack" : "Panorama stitch"
                    state.errorMessage = "\(prefix) failed: \(message)"
                }
                self.pumpQueueIfNeeded(state: state)
            }
        }
    }

    /// Saves the active merged Focus Stack or Panorama for `group` as a brand-new non-destructive file
    /// directly into Apple Photos (`"Kestrel Masters"` album) or the local shoot `"Kestrel Masters"`
    /// subfolder without modifying any original RAW slices.
    ///
    /// Follows Apple's Human Interface Guidelines (https://developer.apple.com/design/human-interface-guidelines)
    /// by keeping computational outputs non-destructive and immediately saveable from the workflow HUD.
    ///
    /// Args:
    ///   group: Active `PhotoGroup` holding a completed Focus Stack or Panorama result.
    ///   state: Shared `KestrelAppState` coordinator.
    ///   focusResult: Optional explicit `FocusStackResult` overriding `state.focusStackResults[group.id]`.
    ///   panoramaResult: Optional explicit `PanoramaResult` overriding `state.panoramaResults[group.id]`.
    ///   isAutomatic: When `true`, suppresses non-fatal alert banners so the user can retry manually.
    public func saveMergedMaster(
        for group: PhotoGroup,
        state: KestrelAppState,
        focusResult: FocusStackResult? = nil,
        panoramaResult: PanoramaResult? = nil,
        isAutomatic: Bool = false
    ) {
        let refAsset = group.primaryAssetID.flatMap { state.asset(forID: $0) }
            ?? group.assetIDs.lazy.compactMap { state.asset(forID: $0) }.first
        let targetGroupID = group.id
        let targetAssetIDs = group.assetIDs
        let resolvedFocus = focusResult ?? state.focusStackResults[targetGroupID]
        let resolvedPanorama = panoramaResult ?? state.panoramaResults[targetGroupID]

        Task { @MainActor [weak self] in
            await self?.performSaveMergedMaster(
                groupID: targetGroupID,
                groupAssetIDs: targetAssetIDs,
                refAsset: refAsset,
                focusResult: resolvedFocus,
                panoramaResult: resolvedPanorama,
                isAutomatic: isAutomatic,
                state: state
            )
        }
    }

    private func performSaveMergedMaster(
        groupID targetGroupID: String,
        groupAssetIDs: [String],
        refAsset: PhotoAsset?,
        focusResult: FocusStackResult?,
        panoramaResult: PanoramaResult?,
        isAutomatic: Bool,
        state: KestrelAppState
    ) async {
        guard !savingMasterGroupIDs.contains(targetGroupID) else { return }

        let baseName = refAsset.map { ($0.filename as NSString).deletingPathExtension } ?? targetGroupID

        var keywords: [String] = ["Kestrel"]
        let exportItem: MergedMasterExportItem
        if let stackResult = focusResult {
            keywords.append("Focus Stack")
            appendSpeciesKeywords(assetIDs: groupAssetIDs, refAsset: refAsset, state: state, into: &keywords)
            let exportImage = stackResult.isCompactedForPreview
                ? (stackResult.displayPreviewImage ?? stackResult.fusedImage)
                : stackResult.fusedImage
            exportItem = MergedMasterExportItem(
                title: "\(baseName)_FocusStack",
                cgImage: exportImage,
                referenceAsset: refAsset,
                keywords: keywords,
                caption: "Merged from \(stackResult.fusedSliceCount) focus slices in Kestrel"
            )
        } else if let panoResult = panoramaResult {
            keywords.append("Panorama")
            appendSpeciesKeywords(assetIDs: groupAssetIDs, refAsset: refAsset, state: state, into: &keywords)
            let exportImage = panoResult.isCompactedForPreview
                ? (panoResult.displayPreviewImage ?? panoResult.stitchedImage)
                : panoResult.stitchedImage
            exportItem = MergedMasterExportItem(
                title: "\(baseName)_Panorama",
                cgImage: exportImage,
                referenceAsset: refAsset,
                keywords: keywords,
                caption: "Stitched \(panoResult.resolvedProjection.rawValue) panorama in Kestrel"
            )
        } else {
            return
        }

        let isLocalFileOrigin: Bool
        let destination: ExportDestination
        if case let .localFile(fileURL)? = refAsset?.origin {
            isLocalFileOrigin = true
            destination = .localDirectory(
                fileURL.deletingLastPathComponent().appendingPathComponent("Kestrel Masters", isDirectory: true)
            )
        } else {
            isLocalFileOrigin = false
            destination = .applePhotosAlbum(albumTitle: "Kestrel Masters")
        }

        let request = ExportRequest(
            pickedAssets: [],
            mergedMasters: [exportItem],
            destination: destination,
            masterFormat: state.preferredExportFormat,
            syncFavoritesToExistingPhotos: false
        )

        savingMasterGroupIDs.insert(targetGroupID)
        let exporter = state.services.exporter
        do {
            let result = try await exporter.export(request) { _ in }
            savingMasterGroupIDs.remove(targetGroupID)
            savedMasterGroupIDs.insert(targetGroupID)
            if let createdID = result.createdMasterIdentifiers.first {
                state.savedMasterIdentifierByGroupID[targetGroupID] = createdID
                state.linkExportedMergedMasterIdentifier(createdID, forGroupID: targetGroupID)
            }
            state.markMergedMasterSavedAndCompactIfBackground(for: targetGroupID)
            if !isLocalFileOrigin {
                Task { await state.refreshAlbumsQuietly() }
            }
            if !isAutomatic || (state.workspaceMode == .loupe && state.selectedGroupID == targetGroupID) {
                state.showTransientHUD("Saved to \(result.destinationSummary)")
            }
        } catch is CancellationError {
            savingMasterGroupIDs.remove(targetGroupID)
        } catch {
            savingMasterGroupIDs.remove(targetGroupID)
            if isAutomatic {
                Self.logger.error(
                    "Automatic save to Kestrel Masters failed for \(targetGroupID, privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
            } else {
                state.errorMessage = "Could not save merged master: \(error.localizedDescription)"
            }
        }
    }

    private func appendSpeciesKeywords(
        assetIDs: [String],
        refAsset: PhotoAsset?,
        state: KestrelAppState,
        into keywords: inout [String]
    ) {
        var seen = Set(keywords)
        let candidateIDs = [refAsset?.id].compactMap { $0 } + assetIDs
        for id in candidateIDs {
            if let prediction = state.speciesPredictions[id] {
                let common = prediction.primary.commonName.trimmingCharacters(in: .whitespacesAndNewlines)
                if !common.isEmpty, seen.insert(common).inserted {
                    keywords.append(common)
                }
                let scientific = prediction.primary.scientificName.trimmingCharacters(in: .whitespacesAndNewlines)
                if !scientific.isEmpty, seen.insert(scientific).inserted {
                    keywords.append(scientific)
                }
                return
            }
        }
        if let species = refAsset?.speciesLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
           !species.isEmpty,
           seen.insert(species).inserted {
            keywords.append(species)
        }
    }

    private func updateRunningJob(
        id jobID: UUID,
        stage: String,
        progress: Double,
        startedAt: Date
    ) {
        guard activeWorkerJobID == jobID,
              let index = jobs.firstIndex(where: { $0.id == jobID }) else {
            return
        }
        let clampedProgress = min(1.0, max(0.0, progress))
        jobs[index].state = .running(stage: stage, progress: clampedProgress)

        let elapsed = Date().timeIntervalSince(startedAt)
        if clampedProgress >= 0.06 && elapsed >= 0.25 {
            let instantRemaining = elapsed * (1.0 - clampedProgress) / clampedProgress
            if instantRemaining.isFinite && instantRemaining >= 0.0 {
                if let previous = jobs[index].estimatedSecondsRemaining {
                    jobs[index].estimatedSecondsRemaining = 0.35 * instantRemaining + 0.65 * previous
                } else {
                    jobs[index].estimatedSecondsRemaining = instantRemaining
                }
            }
        }

        switch jobs[index].kind {
        case .focusStack:
            focusStackStageLabel = stage
            focusStackProgress = clampedProgress
        case .panorama:
            panoramaStageLabel = stage
            panoramaProgress = clampedProgress
        }
    }

    private func finishRunningJob(id jobID: UUID, state finalState: MergeJobState) {
        if let index = jobs.firstIndex(where: { $0.id == jobID }) {
            jobs[index].state = finalState
            jobs[index].estimatedSecondsRemaining = nil
            nextCompletionSequence &+= 1
            completionSequenceByJobID[jobID] = nextCompletionSequence
        }
        activeWorkerJobID = nil
        activeWorkerTask = nil
        syncLegacyActiveState(for: nil)
        pruneFinishedJobHistoryIfNeeded()
    }

    private func pruneFinishedJobHistoryIfNeeded() {
        let finished = finishedJobs
        guard finished.count > maxFinishedJobHistory else { return }
        let evictedIDs = Set(finished.dropFirst(maxFinishedJobHistory).map(\.id))
        jobs.removeAll { evictedIDs.contains($0.id) }
        for id in evictedIDs {
            completionSequenceByJobID.removeValue(forKey: id)
        }
    }

    private func resolveTargetGroupID(
        for job: BackgroundMergeJob,
        in state: KestrelAppState
    ) -> String {
        if state.group(forID: job.groupID) != nil {
            return job.groupID
        }
        if let primaryID = job.primaryAssetID,
           let currentGroup = state.groups.first(where: { $0.assetIDs.contains(primaryID) }) {
            return currentGroup.id
        }
        return job.groupID
    }

    private func syncLegacyActiveState(for activeJob: BackgroundMergeJob?) {
        guard let activeJob, case let .running(stage, progress) = activeJob.state else {
            isMergingFocusStack = false
            activeFocusGroupID = nil
            focusStackStageLabel = ""
            focusStackProgress = 0.0
            isStitchingPanorama = false
            activePanoramaGroupID = nil
            panoramaStageLabel = ""
            panoramaProgress = 0.0
            return
        }
        switch activeJob.kind {
        case .focusStack:
            isMergingFocusStack = true
            activeFocusGroupID = activeJob.groupID
            focusStackStageLabel = stage
            focusStackProgress = progress
            isStitchingPanorama = false
            activePanoramaGroupID = nil
            panoramaStageLabel = ""
            panoramaProgress = 0.0
        case .panorama:
            isStitchingPanorama = true
            activePanoramaGroupID = activeJob.groupID
            panoramaStageLabel = stage
            panoramaProgress = progress
            isMergingFocusStack = false
            activeFocusGroupID = nil
            focusStackStageLabel = ""
            focusStackProgress = 0.0
        }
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

        state.recordUserGroupMutation(forAssetIDs: group.assetIDs)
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

        state.recordUserGroupMutation(forAssetIDs: group.assetIDs + nextGroup.assetIDs)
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
        if fallbackGroups == nil || !range.isEmpty,
           range.lowerBound >= 0,
           range.upperBound <= state.groups.count {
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
                        expectedCurrentIDs: nil,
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
        Group {
            if let group = state.selectedGroup, shouldDisplayHUD(for: group) {
                if let linked = activeLinkedPanoramaMaster, state.panoramaResults[group.id] == nil {
                    exportedPanoramaMasterControls(for: linked)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(
                            Capsule()
                                .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75)
                        )
                        .shadow(color: .black.opacity(0.24), radius: 10, y: 3)
                        .accessibilityElement(children: .contain)
                        .accessibilityLabel("Exported panorama master controls")
                } else if let linked = activeLinkedFocusStackMaster, state.focusStackResults[group.id] == nil {
                    exportedFocusStackMasterControls(for: linked)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(
                            Capsule()
                                .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75)
                        )
                        .shadow(color: .black.opacity(0.24), radius: 10, y: 3)
                        .accessibilityElement(children: .contain)
                        .accessibilityLabel("Exported focus stack master controls")
                } else {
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
        }
        .onAppear {
            controller.activeFocusPreviewGroupID = state.selectedGroupID
            controller.activePanoramaAdjustGroupID = state.selectedGroupID
        }
        .onChange(of: state.selectedGroupID) { _, newGroupID in
            controller.isPanoramaAdjustPopoverPresented = false
            controller.activeFocusPreviewGroupID = newGroupID
            controller.activePanoramaAdjustGroupID = newGroupID
        }
        .confirmationDialog(
            "Convert All Panoramas in View to Bursts?",
            isPresented: Binding(
                get: { controller.isConvertAllPanoramasConfirmPresented },
                set: { controller.isConvertAllPanoramasConfirmPresented = $0 }
            ),
            titleVisibility: .visible
        ) {
            Button("Convert to Bursts", role: .destructive) {
                _ = state.convertAllPanoramasInViewToBursts()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            let count = state.groupCount(for: .panoramas)
            Text("This reclassifies \(count) panorama \(count == 1 ? "group" : "groups") as burst sequences. You can undo this change with ⌘Z.")
        }
    }

    private var activeLinkedPanoramaMaster: MergedMasterRecord? {
        guard let linked = state.activeLinkedMergedMasterForSelectedAsset(),
              linked.kind == .panorama else {
            return nil
        }
        return linked
    }

    private var activeLinkedFocusStackMaster: MergedMasterRecord? {
        guard let linked = state.activeLinkedMergedMasterForSelectedAsset(),
              linked.kind == .focusBracket else {
            return nil
        }
        return linked
    }

    private func shouldDisplayHUD(for group: PhotoGroup) -> Bool {
        group.kind == .focusBracket
            || group.kind == .panorama
            || group.count > 1
            || activeLinkedPanoramaMaster != nil
            || activeLinkedFocusStackMaster != nil
    }

    /// Compact `Result | Alignment` inspection capsule for an already-exported `"Kestrel Masters"`
    /// panorama linked to its persisted tile pyramid, diagnostic alignment map, and source frames.
    ///
    /// Designed per Apple's Human Interface Guidelines
    /// (https://developer.apple.com/design/human-interface-guidelines) to stay minimal by omitting
    /// re-stitch, reclassification, and save actions on finalized masters while offering one-click
    /// navigation back to the originating capture sweep.
    ///
    /// Args:
    ///   linked: Persisted `MergedMasterRecord` linked to the active exported panorama asset.
    ///
    /// Returns:
    ///   A compact `HStack` containing metadata readout, per-master mode picker, and source-frame jump.
    private func exportedPanoramaMasterControls(for linked: MergedMasterRecord) -> some View {
        let hasAlignmentMap = linked.alignmentMapPath != nil
        let projectionLabel = linked.projection?.rawValue ?? "Stitched"
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                Label {
                    Text("Panorama · \(projectionLabel) · \(linked.pixelWidth) × \(linked.pixelHeight)")
                        .font(.caption.monospacedDigit().weight(.medium))
                        .lineLimit(1)
                } icon: {
                    Image(systemName: "pano")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .fixedSize(horizontal: true, vertical: false)

                Divider().frame(height: 14)

                exportedPanoramaModePicker(for: linked, hasAlignmentMap: hasAlignmentMap)

                jumpToSourceFramesButton(for: linked, compact: false)
            }

            HStack(spacing: 8) {
                Image(systemName: "pano")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                exportedPanoramaModePicker(for: linked, hasAlignmentMap: hasAlignmentMap)

                jumpToSourceFramesButton(for: linked, compact: true)
            }
        }
    }

    private func exportedPanoramaModePicker(for linked: MergedMasterRecord, hasAlignmentMap: Bool) -> some View {
        Picker("Panorama Preview", selection: Binding(
            get: { controller.panoramaPreviewMode(for: linked.masterID) },
            set: { newMode in
                controller.setPanoramaPreviewMode(newMode, for: linked.masterID)
            }
        )) {
            ForEach(PanoramaPreviewMode.allCases) { mode in
                Text(mode.rawValue).tag(mode)
            }
        }
        .labelsHidden()
        .pickerStyle(.segmented)
        .controlSize(.small)
        .frame(width: 138)
        .fixedSize(horizontal: true, vertical: false)
        .disabled(!hasAlignmentMap && controller.panoramaPreviewMode(for: linked.masterID) == .result)
        .help(
            hasAlignmentMap
                ? "Switch between full-resolution tiled panorama and diagnostic Alignment, Seams & Matched Features map"
                : "Alignment map unavailable for this exported panorama master"
        )
        .accessibilityLabel("Panorama preview mode")
    }

    /// Compact `Result | Split | Source Map` inspection capsule for an already-exported
    /// `"Kestrel Masters"` focus stack linked to its persisted preview, reference frame,
    /// coverage map, and originating source slices.
    ///
    /// Designed per Apple's Human Interface Guidelines
    /// (https://developer.apple.com/design/human-interface-guidelines).
    ///
    /// Args:
    ///   linked: Persisted `MergedMasterRecord` linked to the active exported focus stack asset.
    ///
    /// Returns:
    ///   A compact `HStack` containing metadata readout, per-master mode picker, and source-frame jump.
    private func exportedFocusStackMasterControls(for linked: MergedMasterRecord) -> some View {
        let hasCoverageMap = linked.coverageMapPath != nil
        let hasReference = Self.inferredReferencePreviewURL(for: linked) != nil
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                Label {
                    Text("Focus Stack · \(linked.fusedSliceCount) slices · \(linked.pixelWidth) × \(linked.pixelHeight)")
                        .font(.caption.monospacedDigit().weight(.medium))
                        .lineLimit(1)
                } icon: {
                    Image(systemName: "camera.metering.multispot")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .fixedSize(horizontal: true, vertical: false)

                Divider().frame(height: 14)

                exportedFocusStackModePicker(for: linked, hasCoverageMap: hasCoverageMap, hasReference: hasReference)

                jumpToSourceFramesButton(for: linked, compact: false)
            }

            HStack(spacing: 8) {
                Image(systemName: "camera.metering.multispot")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                exportedFocusStackModePicker(for: linked, hasCoverageMap: hasCoverageMap, hasReference: hasReference)

                jumpToSourceFramesButton(for: linked, compact: true)
            }
        }
    }

    private func exportedFocusStackModePicker(
        for linked: MergedMasterRecord,
        hasCoverageMap: Bool,
        hasReference: Bool
    ) -> some View {
        let modes = FocusStackPreviewMode.allCases.filter { mode in
            switch mode {
            case .result: return true
            case .split: return hasReference
            case .coverageMap: return hasCoverageMap
            }
        }
        return Picker("Focus Stack Preview", selection: Binding(
            get: { controller.focusPreviewMode(for: linked.masterID) },
            set: { newMode in
                controller.setFocusPreviewMode(newMode, for: linked.masterID)
            }
        )) {
            ForEach(modes) { mode in
                Text(mode.rawValue).tag(mode)
            }
        }
        .labelsHidden()
        .pickerStyle(.segmented)
        .controlSize(.small)
        .frame(width: modes.count >= 3 ? 210 : (modes.count == 2 ? 152 : 84))
        .fixedSize(horizontal: true, vertical: false)
        .disabled(modes.count <= 1)
        .help("Switch between fused focus stack preview, before/after split, and slice coverage map")
        .accessibilityLabel("Focus stack preview mode")
    }

    private func jumpToSourceFramesButton(for linked: MergedMasterRecord, compact: Bool) -> some View {
        Button {
            if !state.jumpToSourceFrames(for: linked) {
                state.showTransientHUD("Source Frames Not Loaded")
            }
        } label: {
            if compact {
                Image(systemName: "arrow.uturn.left.circle")
                    .font(.caption.weight(.medium))
            } else {
                Label("Jump to Source Frames", systemImage: "arrow.uturn.left.circle")
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .fixedSize(horizontal: true, vertical: false)
        .help("Jump back to the original capture frames used to create this merged master")
        .accessibilityLabel("Jump to Source Frames")
    }

    fileprivate static func inferredReferencePreviewURL(for record: MergedMasterRecord) -> URL? {
        guard record.kind == .focusBracket else { return nil }
        let anchorPath = record.displayPreviewPath ?? record.coverageMapPath
        guard let anchorPath, !anchorPath.isEmpty else { return nil }
        let candidate = URL(fileURLWithPath: anchorPath, isDirectory: false)
            .deletingLastPathComponent()
            .appendingPathComponent("reference.jpg", isDirectory: false)
        return FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
    }

    // MARK: - Focus Stack HUD Controls

    @ViewBuilder
    private func focusStackControls(for group: PhotoGroup) -> some View {
        ViewThatFits(in: .horizontal) {
            focusStackControlsContent(for: group, compact: false)
            focusStackControlsContent(for: group, compact: true)
        }
    }

    @ViewBuilder
    private func focusStackControlsContent(for group: PhotoGroup, compact: Bool) -> some View {
        let excludedSet = state.excludedFocusSliceIDs[group.id] ?? []
        let includedCount = max(0, group.count - excludedSet.count)
        let mergedResult = state.focusStackResults[group.id]

        HStack(spacing: compact ? 6 : 10) {
            if compact {
                Image(systemName: "camera.metering.multispot")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help(
                        excludedSet.isEmpty
                            ? "Focus Stack · \(group.count) slices"
                            : "Focus Stack · \(includedCount)/\(group.count) slices"
                    )
            } else {
                Label {
                    Text(
                        excludedSet.isEmpty
                            ? "Focus Stack · \(group.count) slices"
                            : "Focus Stack · \(includedCount)/\(group.count) slices"
                    )
                    .font(.caption.monospacedDigit().weight(.medium))
                    .lineLimit(1)
                } icon: {
                    Image(systemName: "camera.metering.multispot")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .fixedSize(horizontal: true, vertical: false)
            }

            if controller.isMergingFocusStack && controller.activeFocusGroupID == group.id {
                Divider().frame(height: 14)

                HStack(spacing: 6) {
                    ProgressView(value: controller.focusStackProgress)
                        .progressViewStyle(.linear)
                        .frame(width: 68)
                    if !compact {
                        Text(controller.focusStackStageLabel)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Button("Cancel") {
                        controller.cancelFocusStackMerge(state: state)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .accessibilityLabel("Cancel focus stack merge")
                }
                .fixedSize(horizontal: true, vertical: false)
            } else if let queuedJob = controller.activeOrQueuedJob(forGroupID: group.id),
                      queuedJob.state == .queued {
                Divider().frame(height: 14)

                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.mini)
                    Text(compact ? "Queued" : "Queued in Background")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Button("Cancel") {
                        controller.cancelJob(id: queuedJob.id, state: state)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .accessibilityLabel("Cancel queued focus stack merge")
                }
                .fixedSize(horizontal: true, vertical: false)
            } else if mergedResult != nil {
                Divider().frame(height: 14)

                Picker("Focus Stack Preview", selection: Binding(
                    get: { controller.focusPreviewMode(for: group.id) },
                    set: { newMode in
                        controller.setFocusPreviewMode(newMode, for: group.id)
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
                .frame(width: compact ? 168 : 210)
                .fixedSize(horizontal: true, vertical: false)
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
                .fixedSize()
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

                if !compact {
                    focusStackModePicker()

                    Button("Re-Merge") {
                        controller.startFocusStackMerge(group: group, state: state)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()
                    .help("Re-merge focus stack with current slice selection and fusion mode")

                    saveMergedMasterButton(for: group)
                        .fixedSize(horizontal: true, vertical: false)

                    Button {
                        state.flagGroupMisclassification(
                            group,
                            correctedKind: .burst,
                            note: "Flagged Not a Focus Stack from Loupe HUD"
                        )
                    } label: {
                        Label("Not a Stack", systemImage: "arrow.uturn.backward.circle")
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize(horizontal: true, vertical: false)
                    .help("Flag misclassified focus stack and convert to Burst")
                } else {
                    saveMergedMasterButton(for: group)
                        .fixedSize(horizontal: true, vertical: false)
                }
            } else {
                Divider().frame(height: 14)

                if let selectedID = state.selectedAssetID, group.assetIDs.contains(selectedID) {
                    let isExcluded = excludedSet.contains(selectedID)
                    Button {
                        controller.toggleFocusSliceExclusion(assetID: selectedID, in: group.id, state: state)
                    } label: {
                        if compact {
                            Image(systemName: isExcluded ? "slash.circle" : "checkmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(isExcluded ? .orange : .primary)
                        } else {
                            Label(
                                isExcluded ? "Excluded" : "Include Slice",
                                systemImage: isExcluded ? "slash.circle" : "checkmark.circle.fill"
                            )
                            .font(.caption.weight(.medium))
                            .foregroundStyle(isExcluded ? .orange : .primary)
                            .lineLimit(1)
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize(horizontal: true, vertical: false)
                    .help("Exclude or include the current slice before merging")
                    .accessibilityLabel(isExcluded ? "Include current slice" : "Exclude current slice")
                }

                if !compact {
                    Button {
                        state.flagGroupMisclassification(
                            group,
                            correctedKind: .burst,
                            note: "Flagged Not a Focus Stack from Loupe HUD"
                        )
                    } label: {
                        Label("Not a Stack", systemImage: "arrow.uturn.backward.circle")
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize(horizontal: true, vertical: false)
                    .help("Flag misclassified focus stack and convert to Burst")

                    focusStackModePicker()
                }

                Button {
                    controller.startFocusStackMerge(group: group, state: state)
                } label: {
                    Label("Merge Stack", systemImage: "square.3.layers.3d")
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .fixedSize(horizontal: true, vertical: false)
                .disabled(includedCount < 2)
                .help("Align and fuse included focus slices on Metal")
            }
        }
    }

    private func focusStackModePicker() -> some View {
        HStack(spacing: 6) {
            Picker("Fusion Mode", selection: Binding(
                get: { controller.focusStackMode },
                set: { controller.focusStackMode = $0 }
            )) {
                ForEach(FocusStackMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .controlSize(.small)
            .frame(width: 132)
            .help("Natural (Guided Depth Map: smooth single-slice bokeh) vs Detailed (Linear Pyramid: crisp crossing hairs & twigs)")
            .accessibilityLabel("Focus stack fusion mode")

            KestrelContextualHelpButton(
                topic: .focusStacking,
                state: state,
                tooltip: "Learn about Natural vs. Detailed Focus Stacking & Source Coverage Map"
            )
        }
    }

    @ViewBuilder
    private func saveMergedMasterButton(for group: PhotoGroup) -> some View {
        let isSaving = controller.savingMasterGroupIDs.contains(group.id)
        let isSaved = controller.savedMasterGroupIDs.contains(group.id)
        let isPhotosOrigin: Bool = {
            let ref = group.primaryAssetID.flatMap { state.asset(forID: $0) }
            if case .localFile = ref?.origin { return false }
            return true
        }()
        let idleLabel = "Save to Kestrel Masters"

        Button {
            controller.saveMergedMaster(for: group, state: state, isAutomatic: false)
        } label: {
            if isSaving {
                HStack(spacing: 5) {
                    ProgressView()
                        .controlSize(.mini)
                    Text("Saving Master…")
                        .font(.caption.weight(.semibold))
                }
            } else if isSaved {
                Label("Saved in Kestrel Masters", systemImage: "checkmark.circle.fill")
                    .font(.caption.weight(.semibold))
            } else {
                Label(idleLabel, systemImage: "square.and.arrow.down")
                    .font(.caption.weight(.semibold))
            }
        }
        .buttonStyle(.borderedProminent)
        .tint(isSaved ? .green : .accentColor)
        .controlSize(.small)
        .disabled(isSaving)
        .help(
            isSaved
                ? "Saved to Kestrel Masters"
                : (isPhotosOrigin
                    ? "Create a new merged photo in Apple Photos (\"Kestrel Masters\" album) without modifying your original RAW frames"
                    : "Save a new merged master file into the \"Kestrel Masters\" subfolder without modifying your original RAW frames")
        )
        .accessibilityLabel(isSaved ? "Saved in Kestrel Masters" : idleLabel)
    }

    // MARK: - Panorama HUD Controls

    @ViewBuilder
    private func panoramaControls(for group: PhotoGroup) -> some View {
        ViewThatFits(in: .horizontal) {
            panoramaControlsContent(for: group, compact: false)
            panoramaControlsContent(for: group, compact: true)
        }
    }

    @ViewBuilder
    private func panoramaControlsContent(for group: PhotoGroup, compact: Bool) -> some View {
        let stitchedResult = state.panoramaResults[group.id]

        HStack(spacing: compact ? 6 : 10) {
            if compact {
                Image(systemName: "pano")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help("Panorama · \(group.count) frames")
            } else {
                Label {
                    Text("Panorama · \(group.count) frames")
                        .font(.caption.monospacedDigit().weight(.medium))
                        .lineLimit(1)
                } icon: {
                    Image(systemName: "pano")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .fixedSize(horizontal: true, vertical: false)
            }

            Divider().frame(height: 14)

            if controller.isStitchingPanorama && controller.activePanoramaGroupID == group.id {
                HStack(spacing: 6) {
                    ProgressView(value: controller.panoramaProgress)
                        .progressViewStyle(.linear)
                        .frame(width: 68)
                    if !compact {
                        Text(controller.panoramaStageLabel)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Button("Cancel") {
                        controller.cancelPanoramaStitch(state: state)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .accessibilityLabel("Cancel panorama stitch")
                }
                .fixedSize(horizontal: true, vertical: false)
            } else if let queuedJob = controller.activeOrQueuedJob(forGroupID: group.id),
                      queuedJob.state == .queued {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.mini)
                    Text(compact ? "Queued" : "Queued in Background")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Button("Cancel") {
                        controller.cancelJob(id: queuedJob.id, state: state)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .accessibilityLabel("Cancel queued panorama stitch")
                }
                .fixedSize(horizontal: true, vertical: false)
            } else {
                if let stitchedResult {
                    let hasAlignmentMap = stitchedResult.alignmentMapImage != nil
                        || stitchedResult.alignmentMapURL != nil
                        || state.linkedMergedMastersByGroupID[group.id]?.alignmentMapPath != nil
                    Picker("Panorama Preview", selection: Binding(
                        get: { controller.panoramaPreviewMode(for: group.id) },
                        set: { newMode in
                            controller.setPanoramaPreviewMode(newMode, for: group.id)
                            controller.hiddenMergedGroupIDs.remove(group.id)
                        }
                    )) {
                        ForEach(PanoramaPreviewMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                    .frame(width: 138)
                    .fixedSize(horizontal: true, vertical: false)
                    .disabled(!hasAlignmentMap && controller.panoramaPreviewMode(for: group.id) == .result)
                    .help(
                        hasAlignmentMap
                            ? "Switch between stitched panorama and diagnostic Alignment, Seams & Matched Features map"
                            : "Alignment map unavailable for this stitch"
                    )
                    .accessibilityLabel("Panorama preview mode")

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
                    .fixedSize()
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

                panoramaAdjustButton(for: group, isRestitch: stitchedResult != nil)

                if stitchedResult != nil {
                    if !compact {
                        Button("Re-Stitch") {
                            controller.startPanoramaStitch(group: group, state: state)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .fixedSize()
                        .help("Re-stitch panorama with current projection, horizon, and boundary warp settings")
                    }

                    saveMergedMasterButton(for: group)
                        .fixedSize(horizontal: true, vertical: false)
                }

                if !compact {
                    Button {
                        state.flagGroupMisclassification(
                            group,
                            correctedKind: .burst,
                            note: "Flagged Not a Panorama from Loupe HUD"
                        )
                    } label: {
                        Label("Not a Pano", systemImage: "arrow.uturn.backward.circle")
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize(horizontal: true, vertical: false)
                    .help("Flag misclassified panorama and convert to Burst")
                }

                if stitchedResult == nil {
                    Button {
                        controller.startPanoramaStitch(group: group, state: state)
                    } label: {
                        Label("Stitch", systemImage: "pano.fill")
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .fixedSize(horizontal: true, vertical: false)
                    .help("Stitch panorama sweep on Metal")
                }
            }
        }
    }

    private func panoramaAdjustButton(for group: PhotoGroup, isRestitch: Bool) -> some View {
        Button {
            controller.isPanoramaAdjustPopoverPresented.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "slider.horizontal.3")
                    .font(.caption)
                Text("Adjust")
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                if controller.hasCustomPanoramaGeometry {
                    Circle()
                        .fill(Color.accentColor)
                        .frame(width: 5, height: 5)
                }
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .fixedSize(horizontal: true, vertical: false)
        .help("Adjust Panorama Projection, Horizon Leveling, Boundary Warp, and Auto-Crop")
        .accessibilityLabel("Adjust panorama geometry")
        .popover(
            isPresented: Binding(
                get: { controller.isPanoramaAdjustPopoverPresented },
                set: { controller.isPanoramaAdjustPopoverPresented = $0 }
            ),
            arrowEdge: .top
        ) {
            panoramaAdjustPopover(for: group, isRestitch: isRestitch)
        }
    }

    private func panoramaAdjustPopover(for group: PhotoGroup, isRestitch: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Panorama Geometry", systemImage: "pano")
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                Spacer()
                if controller.hasCustomPanoramaGeometry {
                    Button("Reset") {
                        controller.resetPanoramaGeometry(for: group.id)
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .accessibilityLabel("Reset panorama geometry settings")
                }
                KestrelContextualHelpButton(
                    topic: .panoramaStitching,
                    state: state,
                    tooltip: "Learn about Projections, Horizon & Boundary Warp",
                    onBeforeOpen: {
                        controller.isPanoramaAdjustPopoverPresented = false
                    }
                )
            }

            VStack(alignment: .leading, spacing: 5) {
                Text("Projection")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                Picker("Projection", selection: Binding(
                    get: { controller.panoramaAdjustSettings(for: group.id).projection },
                    set: { newValue in
                        var s = controller.panoramaAdjustSettings(for: group.id)
                        s.projection = newValue
                        controller.setPanoramaAdjustSettings(s, for: group.id)
                    }
                )) {
                    ForEach(PanoramaProjection.allCases) { proj in
                        Text(proj.rawValue).tag(proj)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.small)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Horizon Level")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                    Spacer()
                    let angle = controller.panoramaAdjustSettings(for: group.id).horizonAngleDegrees
                    Text(String(format: "%+.1f°", angle))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .onTapGesture(count: 2) {
                            var s = controller.panoramaAdjustSettings(for: group.id)
                            s.horizonAngleDegrees = 0.0
                            controller.setPanoramaAdjustSettings(s, for: group.id)
                        }
                }
                Slider(
                    value: Binding(
                        get: { controller.panoramaAdjustSettings(for: group.id).horizonAngleDegrees },
                        set: { newValue in
                            var s = controller.panoramaAdjustSettings(for: group.id)
                            s.horizonAngleDegrees = newValue
                            controller.setPanoramaAdjustSettings(s, for: group.id)
                        }
                    ),
                    in: -10.0...10.0,
                    step: 0.5
                )
                .controlSize(.small)
                .accessibilityLabel("Panorama horizon angle")
                .accessibilityValue(String(format: "%+.1f degrees", controller.panoramaAdjustSettings(for: group.id).horizonAngleDegrees))
                .accessibilityAction(named: "Reset Horizon") {
                    var s = controller.panoramaAdjustSettings(for: group.id)
                    s.horizonAngleDegrees = 0.0
                    controller.setPanoramaAdjustSettings(s, for: group.id)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Boundary Warp")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                    Spacer()
                    let settings = controller.panoramaAdjustSettings(for: group.id)
                    let pct = Int((settings.boundaryWarp * 100.0).rounded())
                    Text(pct == 0 && settings.autoCrop ? "Auto" : "\(pct)%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .onTapGesture(count: 2) {
                            var s = controller.panoramaAdjustSettings(for: group.id)
                            s.boundaryWarp = 0.0
                            controller.setPanoramaAdjustSettings(s, for: group.id)
                        }
                }
                Slider(
                    value: Binding(
                        get: { controller.panoramaAdjustSettings(for: group.id).boundaryWarp },
                        set: { newValue in
                            var s = controller.panoramaAdjustSettings(for: group.id)
                            s.boundaryWarp = newValue
                            controller.setPanoramaAdjustSettings(s, for: group.id)
                        }
                    ),
                    in: 0.0...1.0,
                    step: 0.01
                )
                .controlSize(.small)
                .accessibilityLabel("Panorama boundary warp")
                .accessibilityValue("\(Int((controller.panoramaAdjustSettings(for: group.id).boundaryWarp * 100.0).rounded())) percent")
                .accessibilityAction(named: "Reset Boundary Warp") {
                    var s = controller.panoramaAdjustSettings(for: group.id)
                    s.boundaryWarp = 0.0
                    controller.setPanoramaAdjustSettings(s, for: group.id)
                }
            }

            Toggle(isOn: Binding(
                get: { controller.panoramaAdjustSettings(for: group.id).autoCrop },
                set: { newValue in
                    var s = controller.panoramaAdjustSettings(for: group.id)
                    s.autoCrop = newValue
                    controller.setPanoramaAdjustSettings(s, for: group.id)
                }
            )) {
                Text("Auto-Crop Warp Borders")
                    .font(.caption)
                    .lineLimit(1)
            }
            .toggleStyle(.checkbox)
            .controlSize(.small)

            Divider()

            HStack {
                Spacer()
                Button {
                    controller.isPanoramaAdjustPopoverPresented = false
                    controller.startPanoramaStitch(group: group, state: state)
                } label: {
                    Label(isRestitch ? "Re-Stitch" : "Stitch", systemImage: "pano.fill")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 284)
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

            if let selectedID = state.selectedAssetID, group.assetIDs.contains(selectedID), group.count > 1 {
                let deleteCount = group.count - 1
                Button {
                    state.triggerKeepOnlySelectedInGroup(
                        winnerAssetID: selectedID,
                        inGroupID: group.id,
                        confirmLocalTrash: state.confirmLocalTrashWithDialog
                    )
                } label: {
                    Label("Keep Only This", systemImage: "checkmark.circle.badge.xmark")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .help("Keep only this photo and move the other \(deleteCount) \(deleteCount == 1 ? "frame" : "frames") to Recently Deleted / Trash (⌥⌫)")
                .accessibilityLabel("Keep only this photo and delete \(deleteCount) other burst frames")
            }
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
        let canKeepOnlyCurrent: Bool = {
            guard group.count > 1,
                  let selectedID = state.selectedAssetID else {
                return false
            }
            return group.assetIDs.contains(selectedID)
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
                    controller.isConvertAllPanoramasConfirmPresented = true
                } label: {
                    Label("Convert All Panoramas in View to Bursts…", systemImage: "arrow.uturn.backward.circle")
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

            Divider()

            Button {
                if let selectedID = state.selectedAssetID, group.assetIDs.contains(selectedID) {
                    state.triggerKeepOnlySelectedInGroup(
                        winnerAssetID: selectedID,
                        inGroupID: group.id,
                        confirmLocalTrash: state.confirmLocalTrashWithDialog
                    )
                }
            } label: {
                Label("Keep Only Current Frame (⌥⌫)", systemImage: "checkmark.circle.badge.xmark")
            }
            .disabled(!canKeepOnlyCurrent)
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
/// Split wipe, and Focus Coverage Map) or stitched `PanoramaResult` (Result and diagnostic Alignment,
/// Graph-Cut Seams & RANSAC Matched Features map) over the Loupe canvas.
///
/// Follows Apple's Human Interface Guidelines (https://developer.apple.com/design/human-interface-guidelines)
/// with full 120 Hz two-finger trackpad panning and cursor-anchored pinch magnification across both
/// rendered results and diagnostic maps.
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
        } else if state.selectedGroupID.flatMap({ state.panoramaResults[$0] }) == nil,
                  let linked = state.activeLinkedMergedMasterForSelectedAsset() {
            if linked.kind == .panorama,
               controller.panoramaPreviewMode(for: linked.masterID) == .alignmentMap
                   || linked.tilePyramidDir != nil {
                linkedPanoramaOverlay(record: linked)
            } else if linked.kind == .focusBracket,
                      state.selectedGroupID.flatMap({ state.focusStackResults[$0] }) == nil {
                linkedFocusStackOverlay(record: linked)
            }
        }
    }

    // MARK: - Focus Stack Result / Split / Coverage Map

    @ViewBuilder
    private func focusStackOverlay(result: FocusStackResult) -> some View {
        let displayImage = result.displayPreviewImage ?? result.fusedImage
        let previewMode = controller.focusPreviewMode(for: result.groupID)

        ZStack {
            Color(red: 0.118, green: 0.118, blue: 0.125)

            switch previewMode {
            case .result:
                mergedViewportSurface(
                    pyramidDirectory: nil,
                    manifest: nil,
                    fallbackImage: displayImage,
                    exposureEV: state.exposureEV,
                    focusPeaking: state.showFocusPeaking,
                    accessibilityLabel: "Merged focus stack result"
                )

            case .coverageMap:
                let coverageImage = result.coverageMapImage
                    ?? state.cachedArtifactImage(atPath: result.coverageMapURL?.path)
                    ?? displayImage
                ZStack(alignment: .topLeading) {
                    mergedViewportSurface(
                        pyramidDirectory: nil,
                        manifest: nil,
                        fallbackImage: coverageImage,
                        exposureEV: 0.0,
                        focusPeaking: false,
                        accessibilityLabel: "Focus stack source slice coverage map"
                    )
                    Text("Source Coverage Map · \(result.fusedSliceCount) slices")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(14)
                        .allowsHitTesting(false)
                }

            case .split:
                let beforeImage = result.referencePreviewImage
                    ?? state.cachedArtifactImage(atPath: result.referencePreviewURL?.path)
                    ?? state.activeFallbackImage
                    ?? state.selectedAssetID.flatMap { state.thumbnails[$0] }
                    ?? displayImage
                interactiveSplitView(before: beforeImage, after: displayImage)
            }
        }
        .environment(\.colorScheme, .dark)
    }

    /// Renders an exported `"Kestrel Masters"` focus stack from its persisted preview, reference
    /// frame, and slice coverage map via the Metal viewport (with graceful fallback).
    @ViewBuilder
    private func linkedFocusStackOverlay(record: MergedMasterRecord) -> some View {
        let previewMode = controller.focusPreviewMode(for: record.masterID)
        let previewCG = state.cachedArtifactImage(atPath: record.displayPreviewPath)
            ?? state.activeFallbackImage

        ZStack(alignment: .topLeading) {
            Color(red: 0.118, green: 0.118, blue: 0.125)

            switch previewMode {
            case .result:
                mergedViewportSurface(
                    pyramidDirectory: nil,
                    manifest: nil,
                    fallbackImage: previewCG,
                    exposureEV: state.exposureEV,
                    focusPeaking: state.showFocusPeaking,
                    accessibilityLabel: "Exported focus stack result"
                )

                Text("Focus Stack · \(record.fusedSliceCount) slices · \(record.pixelWidth) × \(record.pixelHeight)")
                    .font(.caption.monospacedDigit().weight(.medium))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(14)
                    .allowsHitTesting(false)

            case .coverageMap:
                let coverageCG = state.cachedArtifactImage(atPath: record.coverageMapPath) ?? previewCG
                mergedViewportSurface(
                    pyramidDirectory: nil,
                    manifest: nil,
                    fallbackImage: coverageCG,
                    exposureEV: 0.0,
                    focusPeaking: false,
                    accessibilityLabel: "Focus stack source slice coverage map"
                )

                Text("Source Coverage Map · \(record.fusedSliceCount) slices")
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(14)
                    .allowsHitTesting(false)

            case .split:
                let referencePath = ContextualGroupWorkflowHUD.inferredReferencePreviewURL(for: record)?.path
                if let afterCG = previewCG,
                   let beforeCG = state.cachedArtifactImage(atPath: referencePath) ?? previewCG {
                    interactiveSplitView(before: beforeCG, after: afterCG)
                } else {
                    mergedViewportSurface(
                        pyramidDirectory: nil,
                        manifest: nil,
                        fallbackImage: previewCG,
                        exposureEV: state.exposureEV,
                        focusPeaking: state.showFocusPeaking,
                        accessibilityLabel: "Exported focus stack result"
                    )
                }
            }
        }
        .environment(\.colorScheme, .dark)
    }

    private func interactiveSplitView(before: CGImage, after: CGImage) -> some View {
        GeometryReader { geo in
            let width = max(geo.size.width, 1)
            let clamped = max(0.05, min(0.95, controller.splitPosition))
            let dividerX = width * clamped
            let handleExcludedRect = CGRect(
                x: dividerX - 18,
                y: 0,
                width: 36,
                height: geo.size.height
            )

            ZStack {
                zoomableImage(
                    after,
                    accessibilityLabel: "Merged focus stack (after)",
                    interactive: true,
                    excludedHitRect: handleExcludedRect
                )

                zoomableImage(
                    before,
                    accessibilityLabel: "Reference slice (before)",
                    interactive: false
                )
                .mask(alignment: .leading) {
                    Rectangle()
                        .frame(width: dividerX, height: geo.size.height)
                }
                .allowsHitTesting(false)

                // Full-height transparent drag strip + vertical hairline & handle.
                Rectangle()
                    .fill(Color.clear)
                    .frame(width: 36, height: geo.size.height)
                    .contentShape(Rectangle())
                    .position(x: dividerX, y: geo.size.height / 2)
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                controller.splitPosition = max(0.05, min(0.95, value.location.x / width))
                            }
                    )
                    .onHover { hovering in
                        controller.updateSplitDividerHoverCursor(hovering: hovering)
                    }
                    .onDisappear {
                        controller.updateSplitDividerHoverCursor(hovering: false)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Before and after split divider")
                    .accessibilityValue("\(Int((clamped * 100).rounded())) percent")
                    .accessibilityHint("Drag left or right to compare original slice and merged result")
                    .accessibilityAdjustableAction { direction in
                        switch direction {
                        case .increment:
                            controller.splitPosition = min(0.95, controller.splitPosition + 0.05)
                        case .decrement:
                            controller.splitPosition = max(0.05, controller.splitPosition - 0.05)
                        @unknown default:
                            break
                        }
                    }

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
                .allowsHitTesting(false)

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

    // MARK: - Stitched Panorama Result & Diagnostic Alignment Map

    @ViewBuilder
    private func mergedViewportSurface(
        pyramidDirectory: URL?,
        manifest: PanoramaTilePyramidManifest?,
        fallbackImage: CGImage?,
        exposureEV: Float,
        focusPeaking: Bool,
        accessibilityLabel: String
    ) -> some View {
        if state.viewportProvider is FallbackViewportSurfaceProvider, let cg = fallbackImage {
            zoomableImage(cg, accessibilityLabel: accessibilityLabel)
        } else {
            state.viewportProvider.makeTiledViewport(
                pyramidDirectory: manifest != nil ? pyramidDirectory : nil,
                manifest: manifest,
                fallbackImage: fallbackImage,
                zoomScale: $state.zoomScale,
                panOffset: $state.panOffset,
                drawableSize: $state.viewportDrawableSize,
                exposureEV: exposureEV,
                focusPeaking: focusPeaking,
                accessibilityDescription: accessibilityLabel,
                onDoubleClick: { state.toggleZoom100() }
            )
        }
    }

    /// Renders a live stitched `PanoramaResult` over the 120 Hz Metal tiled viewport in `.result`
    /// mode and the diagnostic Alignment, Seams & Matched Features map in `.alignmentMap` mode.
    ///
    /// Follows Apple's Human Interface Guidelines
    /// (https://developer.apple.com/design/human-interface-guidelines).
    ///
    /// Args:
    ///   result: Active `PanoramaResult` for the currently selected panorama group.
    ///
    /// Returns:
    ///   Dark-chrome viewport overlay displaying the tiled panorama or alignment map with status badge.
    @ViewBuilder
    private func panoramaOverlay(result: PanoramaResult) -> some View {
        let previewMode = controller.panoramaPreviewMode(for: result.groupID)
        let linkedRecord = state.linkedMergedMastersByGroupID[result.groupID]

        ZStack(alignment: .topLeading) {
            Color(red: 0.118, green: 0.118, blue: 0.125)

            switch previewMode {
            case .result:
                let pyramidURL = result.tilePyramidURL
                    ?? linkedRecord?.tilePyramidDir.map { URL(fileURLWithPath: $0, isDirectory: true) }
                let manifest = state.manifestForTilePyramid(at: pyramidURL)
                let fallbackCG = result.displayPreviewImage ?? result.stitchedImage

                mergedViewportSurface(
                    pyramidDirectory: pyramidURL,
                    manifest: manifest,
                    fallbackImage: fallbackCG,
                    exposureEV: state.exposureEV,
                    focusPeaking: state.showFocusPeaking,
                    accessibilityLabel: "Stitched \(result.resolvedProjection.rawValue) panorama"
                )

                Text("\(result.resolvedProjection.rawValue) · \(result.pixelWidth) × \(result.pixelHeight)")
                    .font(.caption.monospacedDigit().weight(.medium))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(14)
                    .allowsHitTesting(false)

            case .alignmentMap:
                let alignmentPath = result.alignmentMapURL?.path ?? linkedRecord?.alignmentMapPath
                let alignmentCG = result.alignmentMapImage
                    ?? state.cachedArtifactImage(atPath: alignmentPath)
                    ?? result.displayPreviewImage
                    ?? result.stitchedImage

                mergedViewportSurface(
                    pyramidDirectory: nil,
                    manifest: nil,
                    fallbackImage: alignmentCG,
                    exposureEV: 0.0,
                    focusPeaking: false,
                    accessibilityLabel: "Panorama alignment seams and matched features map"
                )

                alignmentBadgeCapsule(
                    matchedFeatureCount: result.matchedFeatureCount,
                    projectionLabel: result.resolvedProjection.rawValue
                )
            }
        }
        .environment(\.colorScheme, .dark)
    }

    /// Renders an exported `"Kestrel Masters"` panorama using its persisted disk-backed tile
    /// pyramid (full `1:1` `L0` streaming on Metal) or persisted Alignment & Seams diagnostic map.
    ///
    /// Follows Apple's Human Interface Guidelines
    /// (https://developer.apple.com/design/human-interface-guidelines).
    ///
    /// Args:
    ///   record: Persisted `MergedMasterRecord` linked to the active exported panorama asset.
    ///
    /// Returns:
    ///   Dark-chrome tiled Metal viewport overlay with projection/dimension or alignment legend capsule.
    @ViewBuilder
    private func linkedPanoramaOverlay(record: MergedMasterRecord) -> some View {
        let previewMode = controller.panoramaPreviewMode(for: record.masterID)
        let projectionLabel = record.projection?.rawValue ?? "Panorama"

        ZStack(alignment: .topLeading) {
            Color(red: 0.118, green: 0.118, blue: 0.125)

            switch previewMode {
            case .result:
                let pyramidURL = record.tilePyramidDir.map { URL(fileURLWithPath: $0, isDirectory: true) }
                let manifest = state.manifestForTilePyramid(at: pyramidURL)
                let fallbackCG = state.cachedArtifactImage(atPath: record.displayPreviewPath)
                    ?? state.activeFallbackImage

                mergedViewportSurface(
                    pyramidDirectory: pyramidURL,
                    manifest: manifest,
                    fallbackImage: fallbackCG,
                    exposureEV: state.exposureEV,
                    focusPeaking: state.showFocusPeaking,
                    accessibilityLabel: "Stitched \(projectionLabel) panorama"
                )

                Text("\(projectionLabel) · \(record.pixelWidth) × \(record.pixelHeight)")
                    .font(.caption.monospacedDigit().weight(.medium))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(14)
                    .allowsHitTesting(false)

            case .alignmentMap:
                let alignmentCG = state.cachedArtifactImage(atPath: record.alignmentMapPath)
                    ?? state.cachedArtifactImage(atPath: record.displayPreviewPath)
                    ?? state.activeFallbackImage

                mergedViewportSurface(
                    pyramidDirectory: nil,
                    manifest: nil,
                    fallbackImage: alignmentCG,
                    exposureEV: 0.0,
                    focusPeaking: false,
                    accessibilityLabel: "Panorama alignment seams and matched features map"
                )

                alignmentBadgeCapsule(
                    matchedFeatureCount: record.matchedFeatureCount,
                    projectionLabel: projectionLabel
                )
            }
        }
        .environment(\.colorScheme, .dark)
    }

    private func alignmentBadgeCapsule(
        matchedFeatureCount: Int,
        projectionLabel: String
    ) -> some View {
        HStack(spacing: 8) {
            Text("Alignment & Seams · \(matchedFeatureCount) matched features · \(projectionLabel)")
                .font(.caption.monospacedDigit().weight(.medium))

            Divider()
                .frame(height: 11)

            HStack(spacing: 4) {
                Circle()
                    .fill(Color.cyan)
                    .frame(width: 6, height: 6)
                Text("Seams")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 4) {
                Circle()
                    .fill(Color.yellow)
                    .frame(width: 6, height: 6)
                Text("RANSAC Matches")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75)
        )
        .padding(14)
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            "Alignment and seams diagnostic map, \(matchedFeatureCount) matched RANSAC features, \(projectionLabel) projection"
        )
    }

    private func zoomableImage(
        _ cgImage: CGImage,
        accessibilityLabel: String,
        interactive: Bool = true,
        excludedHitRect: CGRect? = nil
    ) -> some View {
        GeometryReader { geo in
            let viewW = max(geo.size.width, 1)
            let viewH = max(geo.size.height, 1)

            ZStack {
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
                    .accessibilityLabel(accessibilityLabel)

                if interactive {
                    MergedCanvasTrackpadOverlay(
                        state: state,
                        imageWidth: cgImage.width,
                        imageHeight: cgImage.height,
                        excludedHitRect: excludedHitRect
                    )
                    .frame(width: geo.size.width, height: geo.size.height)
                }
            }
            .contentShape(Rectangle())
        }
    }
}

/// Transparent AppKit gesture surface hosting `MergedCanvasTrackpadNSView` over merged Focus Stack
/// and Panorama canvases for 120 Hz two-finger trackpad pan, Option/Command scroll-zoom, pinch-zoom,
/// click-and-drag pan, and double-click 1:1 inspection.
///
/// Designed per Apple's Human Interface Guidelines (https://developer.apple.com/design/human-interface-guidelines)
/// to match `MetalImageViewport`'s inertial trackpad ergonomics and resign active search-field focus
/// on canvas interaction.
private struct MergedCanvasTrackpadOverlay: NSViewRepresentable {
    let state: KestrelAppState
    let imageWidth: Int
    let imageHeight: Int
    let excludedHitRect: CGRect?

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> MergedCanvasTrackpadNSView {
        let view = MergedCanvasTrackpadNSView(frame: .zero)
        view.coordinator = context.coordinator
        view.excludedHitRectInTopLeftCoordinates = excludedHitRect
        return view
    }

    func updateNSView(_ nsView: MergedCanvasTrackpadNSView, context: Context) {
        context.coordinator.parent = self
        nsView.coordinator = context.coordinator
        nsView.excludedHitRectInTopLeftCoordinates = excludedHitRect
    }

    @MainActor
    final class Coordinator: NSObject {
        var parent: MergedCanvasTrackpadOverlay

        init(parent: MergedCanvasTrackpadOverlay) {
            self.parent = parent
        }

        var currentZoomScale: Float {
            parent.state.zoomScale
        }

        func clearSearchFocusFlagIfNeeded() {
            if parent.state.isSearchFieldFocused {
                parent.state.isSearchFieldFocused = false
            }
        }

        /// Applies a cursor-anchored exponential magnification delta and clamps the resulting
        /// normalized pan offset to the merged canvas bounds.
        ///
        /// Follows Apple's Human Interface Guidelines
        /// (https://developer.apple.com/design/human-interface-guidelines) for cursor-stable
        /// pinch and modifier-scroll zoom on merged Focus Stack and Panorama canvases.
        ///
        /// Args:
        ///   exponentDelta: Signed exponential zoom step clamped to `[-1.2, 1.2]`.
        ///   anchorNDC: Pointer position in clamped `[-1, 1]²` NDC (`+X` right, `+Y` up) kept
        ///     stationary during magnification.
        ///   view: Hosting `MergedCanvasTrackpadNSView` supplying current canvas bounds.
        func applyExponentialZoom(
            exponentDelta: Float,
            anchorNDC: SIMD2<Float> = .zero,
            in view: MergedCanvasTrackpadNSView
        ) {
            let oldZoom = max(parent.state.zoomScale, 1.0)
            let oldPan = parent.state.panOffset
            let clampedStep = max(-1.2, min(1.2, exponentDelta))
            let nextZoom = max(1.0, min(16.0, oldZoom * exp(clampedStep)))
            let ratio = nextZoom / oldZoom
            let candidatePan = anchorNDC - (anchorNDC - oldPan) * ratio
            parent.state.zoomScale = nextZoom
            parent.state.panOffset = MergedCanvasTrackpadNSView.clampPan(
                candidatePan,
                zoom: nextZoom,
                imageWidth: parent.imageWidth,
                imageHeight: parent.imageHeight,
                viewSize: view.bounds.size
            )
        }

        func applyPanDelta(dx: Float, dy: Float, in view: MergedCanvasTrackpadNSView) {
            guard parent.state.zoomScale > 1.005 else {
                if parent.state.panOffset != .zero {
                    parent.state.panOffset = .zero
                }
                return
            }
            let candidate = SIMD2<Float>(
                parent.state.panOffset.x + dx,
                parent.state.panOffset.y + dy
            )
            parent.state.panOffset = MergedCanvasTrackpadNSView.clampPan(
                candidate,
                zoom: parent.state.zoomScale,
                imageWidth: parent.imageWidth,
                imageHeight: parent.imageHeight,
                viewSize: view.bounds.size
            )
        }

        /// Toggles between Fit and true `1:1` (`100%`) magnification on the merged canvas,
        /// anchoring `panOffset` onto `anchorNDC` when zooming in so the clicked point stays
        /// under the cursor.
        ///
        /// Follows Apple's Human Interface Guidelines
        /// (https://developer.apple.com/design/human-interface-guidelines) for direct-manipulation
        /// loupe inspection on macOS photo canvases.
        ///
        /// Args:
        ///   anchorNDC: Pointer position in clamped `[-1, 1]²` NDC (`+X` right, `+Y` up).
        ///   view: Hosting `MergedCanvasTrackpadNSView` supplying current canvas bounds.
        ///
        /// Note:
        ///   When toggling back to Fit from a zoomed state, `toggleZoom100()` resets `panOffset`
        ///   to `.zero` without re-applying an anchor offset.
        func handleDoubleClick(
            anchorNDC: SIMD2<Float> = .zero,
            in view: MergedCanvasTrackpadNSView
        ) {
            let oldZoom = max(parent.state.zoomScale, 1.0)
            let oldPan = parent.state.panOffset
            parent.state.toggleZoom100()
            if oldZoom <= 1.05 && parent.state.zoomScale > 1.05 {
                let ratio = parent.state.zoomScale / oldZoom
                let candidatePan = anchorNDC - (anchorNDC - oldPan) * ratio
                parent.state.panOffset = MergedCanvasTrackpadNSView.clampPan(
                    candidatePan,
                    zoom: parent.state.zoomScale,
                    imageWidth: parent.imageWidth,
                    imageHeight: parent.imageHeight,
                    viewSize: view.bounds.size
                )
            }
        }
    }
}

/// Transparent AppKit `NSView` handling two-finger trackpad panning (`scrollWheel`), Option/Command
/// scroll-zoom, trackpad pinch magnification (`magnify`), click-and-drag panning, and double-click
/// `1:1` loupe toggling for `MergedMasterCanvasOverlay`.
///
/// Follows Apple's Human Interface Guidelines (https://developer.apple.com/design/human-interface-guidelines)
/// by resigning active `NSText` / `NSTextView` first responder focus before processing canvas gestures
/// and clamping pan bounds smoothly per axis.
public final class MergedCanvasTrackpadNSView: NSView {
    fileprivate weak var coordinator: MergedCanvasTrackpadOverlay.Coordinator?
    var excludedHitRectInTopLeftCoordinates: CGRect?
    private var lastDragPoint: NSPoint?

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable for MergedCanvasTrackpadNSView")
    }

    public override var acceptsFirstResponder: Bool { false }

    /// Computes normalized aspect-fit scale `(fitX, fitY)` for an image inside `viewSize`.
    ///
    /// Args:
    ///   imageWidth: Source image pixel width.
    ///   imageHeight: Source image pixel height.
    ///   viewSize: Destination canvas size in points.
    ///
    /// Returns:
    ///   Aspect-fit NDC scale vector where the fitted dimension equals `1.0`.
    public static func computeAspectFitScale(
        imageWidth: Int,
        imageHeight: Int,
        viewSize: CGSize
    ) -> SIMD2<Float> {
        let viewW = max(Float(viewSize.width), 1.0)
        let viewH = max(Float(viewSize.height), 1.0)
        let viewAspect = viewW / viewH
        let imgAspect = Float(max(imageWidth, 1)) / Float(max(imageHeight, 1))

        var fitScale = SIMD2<Float>(1.0, 1.0)
        if imgAspect > viewAspect {
            fitScale.y = viewAspect / imgAspect
        } else {
            fitScale.x = imgAspect / viewAspect
        }
        return fitScale
    }

    /// Clamps a candidate normalized pan vector smoothly per axis using aspect-fit bounds,
    /// falling back to `max(0, zoom - 1.0)` on an axis whose fitted extent is still `<= 1.0`.
    ///
    /// Args:
    ///   pan: Candidate normalized `[-maxPan, maxPan]` pan offset.
    ///   zoom: Active canvas magnification factor (`1.0` = Fit).
    ///   imageWidth: Source image pixel width.
    ///   imageHeight: Source image pixel height.
    ///   viewSize: Destination canvas size in points.
    ///
    /// Returns:
    ///   Clamped `SIMD2<Float>` pan offset (`.zero` when `zoom <= 1.005`).
    public static func clampPan(
        _ pan: SIMD2<Float>,
        zoom: Float,
        imageWidth: Int,
        imageHeight: Int,
        viewSize: CGSize
    ) -> SIMD2<Float> {
        guard zoom > 1.005 else { return .zero }
        let fitScale = computeAspectFitScale(
            imageWidth: imageWidth,
            imageHeight: imageHeight,
            viewSize: viewSize
        )
        let extentX = fitScale.x * zoom
        let extentY = fitScale.y * zoom
        let fallbackMaxPan = max(0.0, zoom - 1.0)
        let maxPanX = extentX > 1.0 ? max(0.0, extentX - 1.0) : fallbackMaxPan
        let maxPanY = extentY > 1.0 ? max(0.0, extentY - 1.0) : fallbackMaxPan
        return SIMD2<Float>(
            max(-maxPanX, min(maxPanX, pan.x)),
            max(-maxPanY, min(maxPanY, pan.y))
        )
    }

    /// Excludes the interactive Before/After split-wipe handle region from AppKit hit-testing so
    /// dragging the SwiftUI split divider remains unobstructed.
    ///
    /// Args:
    ///   point: Point in the superview's coordinate system.
    ///
    /// Returns:
    ///   `nil` inside the excluded split-handle rect; otherwise `super.hitTest(point)`.
    public override func hitTest(_ point: NSPoint) -> NSView? {
        if let excluded = excludedHitRectInTopLeftCoordinates {
            let local = convert(point, from: superview)
            let appKitExcluded = NSRect(
                x: excluded.origin.x,
                y: bounds.height - excluded.maxY,
                width: excluded.width,
                height: excluded.height
            )
            if appKitExcluded.contains(local) {
                return nil
            }
        }
        return super.hitTest(point)
    }

    private func resignTextFirstResponderIfNeeded() {
        if let responder = window?.firstResponder,
           responder is NSText || responder is NSTextView {
            window?.makeFirstResponder(nil)
        }
        coordinator?.clearSearchFocusFlagIfNeeded()
    }

    /// Converts an AppKit event's window location into clamped normalized device coordinates
    /// (`[-1, 1]²`, `+X` right, `+Y` up) for cursor-anchored zoom gestures.
    ///
    /// Follows Apple's Human Interface Guidelines
    /// (https://developer.apple.com/design/human-interface-guidelines) so pinch, modifier-scroll,
    /// and double-click `1:1` magnification keep the merged-canvas pixel under the pointer
    /// stationary.
    ///
    /// Args:
    ///   event: AppKit input event (`magnify`, `scrollWheel`, or `mouseDown`).
    ///
    /// Returns:
    ///   Clamped pointer position in `[-1, 1]²` NDC, or `.zero` when view bounds are degenerate.
    ///
    /// Note:
    ///   AppKit's `NSView` uses non-flipped coordinates (`isFlipped == false`), so `local.y`
    ///   increases bottom-to-top, matching `MergedMasterCanvasOverlay`'s NDC pan convention
    ///   (`.offset(x: pan.x * viewW * 0.5, y: -pan.y * viewH * 0.5)`).
    public func cursorNDC(for event: NSEvent) -> SIMD2<Float> {
        guard bounds.width >= 1.0, bounds.height >= 1.0 else { return .zero }
        let local = convert(event.locationInWindow, from: nil)
        let rawNDC = SIMD2<Float>(
            (Float(local.x - bounds.origin.x) / max(Float(bounds.width), 1.0)) * 2.0 - 1.0,
            (Float(local.y - bounds.origin.y) / max(Float(bounds.height), 1.0)) * 2.0 - 1.0
        )
        return simd_clamp(rawNDC, SIMD2<Float>(repeating: -1.0), SIMD2<Float>(repeating: 1.0))
    }

    /// Handles trackpad pinch magnification anchored at the pointer with aspect-aware pan clamping.
    ///
    /// Args:
    ///   event: AppKit magnification gesture event.
    public override func magnify(with event: NSEvent) {
        resignTextFirstResponderIfNeeded()
        coordinator?.applyExponentialZoom(
            exponentDelta: Float(event.magnification),
            anchorNDC: cursorNDC(for: event),
            in: self
        )
    }

    /// Handles Option/Command scroll-wheel cursor-anchored exponential zoom and zoomed
    /// two-finger trackpad panning with native macOS inertial momentum at 120 Hz.
    ///
    /// Args:
    ///   event: AppKit scroll-wheel event.
    public override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.option) || event.modifierFlags.contains(.command) {
            resignTextFirstResponderIfNeeded()
            let step = Float(event.scrollingDeltaY) * (event.hasPreciseScrollingDeltas ? 0.008 : 0.06)
            coordinator?.applyExponentialZoom(
                exponentDelta: step,
                anchorNDC: cursorNDC(for: event),
                in: self
            )
        } else if (coordinator?.currentZoomScale ?? 1.0) > 1.005 {
            resignTextFirstResponderIfNeeded()
            let scale: Float = event.hasPreciseScrollingDeltas ? 1.0 : 10.0
            let w = max(Float(bounds.width), 1.0)
            let h = max(Float(bounds.height), 1.0)
            let dx = Float(event.scrollingDeltaX) * scale * 2.0 / w
            let dy = -Float(event.scrollingDeltaY) * scale * 2.0 / h
            coordinator?.applyPanDelta(dx: dx, dy: dy, in: self)
        } else {
            super.scrollWheel(with: event)
        }
    }

    /// Handles primary clicks: resigns active text focus, toggles cursor-anchored `1:1` zoom
    /// on double-click, and initializes click-and-drag pan tracking.
    ///
    /// Args:
    ///   event: AppKit primary mouse-down event.
    public override func mouseDown(with event: NSEvent) {
        resignTextFirstResponderIfNeeded()
        if event.clickCount == 2 {
            coordinator?.handleDoubleClick(anchorNDC: cursorNDC(for: event), in: self)
            lastDragPoint = nil
        } else {
            lastDragPoint = convert(event.locationInWindow, from: nil)
        }
    }

    /// Handles click-and-drag panning while zoomed beyond `1.005x`.
    ///
    /// Args:
    ///   event: AppKit primary mouse-dragged event.
    public override func mouseDragged(with event: NSEvent) {
        let current = convert(event.locationInWindow, from: nil)
        if let prev = lastDragPoint, (coordinator?.currentZoomScale ?? 1.0) > 1.005 {
            let w = max(Float(bounds.width), 1.0)
            let h = max(Float(bounds.height), 1.0)
            coordinator?.applyPanDelta(
                dx: Float(current.x - prev.x) * 2.0 / w,
                dy: Float(current.y - prev.y) * 2.0 / h,
                in: self
            )
        }
        lastDragPoint = current
    }

    /// Ends click-and-drag pan tracking on mouse release.
    ///
    /// Args:
    ///   event: AppKit primary mouse-up event.
    public override func mouseUp(with event: NSEvent) {
        lastDragPoint = nil
    }
}
