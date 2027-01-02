import AppKit
import KestrelCore
import SwiftUI
import UniformTypeIdentifiers

/// Primary macOS workspace built on `NavigationSplitView`, a centered 3-mode workspace switcher
/// (`Gallery` `⌘1` / `G`, `Loupe` `⌘2`, `Insights` `⌘3`), and on-demand `.inspector(isPresented:)`.
///
/// Inspired by Apple Photos and Pixelmator Pro and aligned with Apple's Human Interface Guidelines
/// (https://developer.apple.com/design/human-interface-guidelines).
public struct KestrelRootView: View {
    @Bindable var state: KestrelAppState

    /// Creates the root Kestrel workspace view.
    ///
    /// Args:
    ///   state: Shared `@MainActor` `KestrelAppState` coordinator.
    public init(state: KestrelAppState) {
        self.state = state
    }

    public var body: some View {
        let wildlifeStore = WildlifePreferencesStore.shared(for: state)
        NavigationSplitView {
            KestrelSidebarView(state: state)
                .navigationSplitViewColumnWidth(min: 225, ideal: 255, max: 320)
        } detail: {
            VStack(spacing: 0) {
                if state.photosAccessState == .limited
                    && state.isShowingPhotosSource
                    && !state.isLimitedAccessBannerDismissed {
                    limitedPhotosAccessBanner
                    Divider()
                }

                ZStack(alignment: .bottom) {
                    detailWorkspace

                    if let banner = state.completedMergeBanner {
                        let bottomPadding: CGFloat = state.workspaceMode == .loupe
                            ? (state.displayedFilmstripAssets.count > 1 ? 168 : 74)
                            : 18
                        completedMergeBannerCapsule(banner)
                            .padding(.bottom, bottomPadding)
                    }
                }
            }
            .transaction { tx in
                tx.disablesAnimations = true
                tx.animation = nil
            }
            .inspector(
                isPresented: Binding(
                    get: { state.showInspector && state.workspaceMode != .gallery },
                    set: { newValue in
                        if state.workspaceMode != .gallery {
                            state.showInspector = newValue
                        } else if !newValue {
                            state.showInspector = false
                        }
                    }
                )
            ) {
                InspectorView(state: state)
                    .inspectorColumnWidth(min: 255, ideal: 280, max: 350)
            }
        }
        .toolbar {
            if !state.assets.isEmpty {
                ToolbarItem(id: "kestrel.workspaceMode", placement: .principal) {
                    Picker("Workspace View", selection: $state.workspaceMode) {
                        ForEach(WorkspaceMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 220)
                    .help("Switch between Gallery (⌘1 / G), Loupe (⌘2), and Insights (⌘3)")
                }
            }

            // Keep each toolbar control in its own dedicated, stable `ToolbarItem` (rather than mixing
            // conditional Loupe items, morphing progress text, and `NSSearchField` inside a single shared
            // Liquid Glass `ToolbarItemGroup`, which causes macOS SwiftUI `glassEffect()` multi-update faults
            // when switching workspace tabs during an active wildlife scan).
            if !state.assets.isEmpty {
                ToolbarItem(id: "kestrel.activity", placement: .primaryAction) {
                    UnifiedActivityToolbarView(state: state)
                }

                if state.workspaceMode == .loupe {
                    ToolbarItem(id: "kestrel.favorite", placement: .primaryAction) {
                        LoupeFavoriteToolbarButton(state: state)
                    }
                }

                ToolbarItem(id: "kestrel.export", placement: .primaryAction) {
                    Button {
                        state.showExportPopover.toggle()
                    } label: {
                        Label("Export", systemImage: "square.and.arrow.up")
                    }
                    .help("Send Favorites & Merged Masters to Apple Photos or Disk (⇧⌘E)")
                    .popover(isPresented: $state.showExportPopover, arrowEdge: .bottom) {
                        ExportPicksPopoverView(state: state) {
                            state.showExportPopover = false
                        }
                    }
                }
            }

            ToolbarItem(id: "kestrel.inspector", placement: .primaryAction) {
                Button {
                    state.showInspector.toggle()
                } label: {
                    Label("Info", systemImage: "info.circle")
                }
                .disabled(state.workspaceMode == .gallery)
                .help(
                    state.workspaceMode == .gallery
                        ? "Switch to Loupe or Insights to inspect photo metadata"
                        : "Toggle Info Inspector (I or ⌥⌘I)"
                )
            }

            if !state.assets.isEmpty {
                ToolbarItem(id: "kestrel.search", placement: .primaryAction) {
                    ToolbarSearchField(
                        text: $state.searchQuery,
                        isFocused: $state.isSearchFieldFocused,
                        focusTrigger: state.searchFocusTrigger,
                        placeholder: "Search…",
                        tooltip: "Search birds, plants, species, camera, lens, or focal length (⌘F)"
                    ) {
                        if state.workspaceMode == .loupe {
                            state.isCompareModeActive = false
                            state.workspaceMode = .gallery
                        }
                    }
                    .frame(width: 175)
                    .help("Search birds, plants, species, camera, lens, or focal length (⌘F)")
                }
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $state.isDropTargeted) { providers in
            handleDrop(providers)
        }
        .sheet(isPresented: $state.showKeyboardShortcutsSheet) {
            KestrelKeyboardShortcutsSheetView(state: state)
        }
        .alert(
            "Download Offline Wildlife Model?",
            isPresented: Binding(
                get: { wildlifeStore.isModelPackPromptPresented },
                set: { wildlifeStore.isModelPackPromptPresented = $0 }
            )
        ) {
            Button("Download Wildlife Model (\(KestrelReleaseDefaults.defaultModelPackSizeLabel))") {
                wildlifeStore.downloadDefaultModelPack(state: state)
            }
            Button("Link Local Folder…") {
                wildlifeStore.promptImportLocalModelPack(state: state)
            }
            Button("Not Now", role: .cancel) {}
        } message: {
            Text("BioCLIP 2.5 (\(KestrelReleaseDefaults.defaultModelPackSizeLabel)) identifies 36,059 species and families 100% offline on the Apple Neural Engine. You can keep culling, stacking, and stitching without it.")
        }
        .task {
            await state.bootstrap()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            guard state.isBootstrapped else { return }
            if !state.photosAccessState.canRead && state.photosAccessState != .notDetermined {
                state.retryPhotosAccessCheck()
            } else if state.photosAccessState == .limited {
                state.refreshPhotosAccessState()
            }
        }
        .navigationTitle(state.windowTitle)
        .navigationSubtitle(state.windowSubtitle)
    }

    // MARK: - Detail Workspace Dispatcher

    @ViewBuilder
    private var detailWorkspace: some View {
        if state.assets.isEmpty {
            KestrelLoupeColumnView(state: state)
        } else {
            switch state.workspaceMode {
            case .gallery:
                GroupGalleryGridView(state: state)
            case .loupe:
                KestrelLoupeColumnView(state: state)
            case .insights:
                ShootInsightsView(state: state)
            }
        }
    }

    /// Subtle, dismissible banner strip surfaced at the top of the workspace when browsing Apple
    /// Photos with Limited Photos access.
    private var limitedPhotosAccessBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "photo.on.rectangle.angled")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)

            Text("Limited Photos access — Kestrel only sees photos you selected.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)

            Spacer(minLength: 8)

            Button("Manage Access…") {
                state.openPhotosPrivacySettings()
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)

            Button {
                state.isLimitedAccessBannerDismissed = true
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Dismiss limited access banner")
            .accessibilityLabel("Dismiss limited access banner")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(.bar)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Limited Photos access banner")
    }

    /// Floating completion jump capsule surfaced over `Gallery`, `Loupe`, and `Insights` when a
    /// background Focus Stack or Panorama job finishes while the user is working elsewhere.
    ///
    /// Designed per Apple's Human Interface Guidelines (https://developer.apple.com/design/human-interface-guidelines)
    /// to remain non-modal, brief, and directly actionable without colliding with the Loupe filmstrip
    /// or Gallery density HUD.
    ///
    /// Args:
    ///   banner: Active `CompletedMergeBanner` payload identifying the finished group and summary.
    ///
    /// Returns:
    ///   A floating `.ultraThinMaterial` capsule with one-click `View` navigation and dismiss action.
    private func completedMergeBannerCapsule(_ banner: CompletedMergeBanner) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.green)

            Text(banner.message)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)

            Button("View") {
                state.jumpToMergedGroup(
                    groupID: banner.groupID,
                    primaryAssetID: banner.primaryAssetID
                )
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.mini)
            .help("Jump directly to the completed merge in Loupe")
            .accessibilityLabel("View \(banner.message)")

            Button {
                state.dismissCompletedMergeBanner()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Dismiss completion banner")
            .accessibilityLabel("Dismiss completed merge banner")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(Color.primary.opacity(0.16), lineWidth: 0.75)
        )
        .shadow(color: .black.opacity(0.32), radius: 10, y: 4)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Completed merge: \(banner.message)")
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }) else {
            return false
        }
        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
            guard let data = item as? Data,
                  let url = URL(dataRepresentation: data, relativeTo: nil) else { return }
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) {
                let folder = isDir.boolValue ? url : url.deletingLastPathComponent()
                Task { @MainActor in
                    state.openFolder(folder)
                }
            }
        }
        return true
    }
}

// MARK: - Isolated Loupe Favorite Control (Prevents Root & Sidebar Re-Evaluation on Arrow Scrub)

/// Icon-only Loupe favorite toggle isolated from `KestrelRootView.body` so arrow-key scrubbing
/// does not trigger full root or sidebar re-evaluation.
///
/// Designed per Apple's Human Interface Guidelines
/// (https://developer.apple.com/design/human-interface-guidelines).
private struct LoupeFavoriteToolbarButton: View {
    @Bindable var state: KestrelAppState

    var body: some View {
        let isFavorite = state.selectedAsset?.isFavorite ?? false
        Button {
            state.toggleFavorite()
        } label: {
            Label(
                isFavorite ? "Unfavorite" : "Favorite",
                systemImage: isFavorite ? "heart.fill" : "heart"
            )
            .foregroundStyle(isFavorite ? Color.pink : Color.primary)
        }
        .labelStyle(.iconOnly)
        .disabled(state.selectedAsset == nil)
        .help(isFavorite ? "Unfavorite Photo (.)" : "Favorite Photo (.)")
    }
}

// MARK: - Unified Top-Toolbar Background Activity Control (Wildlife Scan + Background Merges)

/// Single unified top-toolbar activity slot consolidating Wildlife Identification and
/// Background Merges (Focus Stack / Panorama) into one calm macOS toolbar control.
///
/// Displays an icon-only sparkles button when completely idle and morphs into a compact circular
/// progress ring with concise count/percentage plus a sibling stop/dismiss control when work is
/// active, queued, or awaiting review, aligned with Apple's Human Interface Guidelines
/// (https://developer.apple.com/design/human-interface-guidelines).
private struct UnifiedActivityToolbarView: View {
    @Bindable var state: KestrelAppState

    private var activityPopoverBinding: Binding<Bool> {
        $state.showWildlifeProgressPopover
    }

    var body: some View {
        let workflow = ContextualWorkflowController.shared(for: state)
        let wildlifeStore = WildlifePreferencesStore.shared(for: state)
        let isDownloadingModel = isModelPackDownloading(wildlifeStore: wildlifeStore)
        let modelDownloadProgress = activeModelDownloadProgress(wildlifeStore: wildlifeStore)
        let modelDownloadStage = activeModelDownloadStage()
        let isScanning = state.isScanningWildlife
        let hasMergePill = workflow.hasVisibleToolbarPill
        let isActiveOrVisible = isDownloadingModel || isScanning || hasMergePill
        let hasActiveOrQueuedMerge = workflow.hasActiveOrQueuedJobs
        let hasFinishedMerge = !workflow.finishedJobs.isEmpty
        let allFinishedFailed = hasFinishedMerge && workflow.finishedJobs.allSatisfy { job in
            if case .failed = job.state {
                return true
            }
            return false
        }

        // Stable single-root `HStack` + unconditional `.popover` without `.buttonStyle(.plain)` on
        // the sibling stop/dismiss button prevents macOS SwiftUI `glassEffect()` multi-update faults
        // and renders both active buttons cleanly inside one shared Liquid Glass capsule.
        HStack(spacing: 6) {
            if isActiveOrVisible {
                Button {
                    state.showWildlifeProgressPopover.toggle()
                } label: {
                    HStack(spacing: 6) {
                        activeLeadingIndicator(
                            workflow: workflow,
                            isDownloadingModel: isDownloadingModel,
                            modelDownloadProgress: modelDownloadProgress,
                            isScanning: isScanning,
                            allFinishedFailed: allFinishedFailed
                        )
                        Text(
                            compactToolbarStatusText(
                                workflow: workflow,
                                isDownloadingModel: isDownloadingModel,
                                modelDownloadProgress: modelDownloadProgress,
                                isScanning: isScanning,
                                allFinishedFailed: allFinishedFailed
                            )
                        )
                            .font(.caption.monospacedDigit().weight(.medium))
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 4)
                }
                .help("Inspect background wildlife model, identification, and merge activity")
                .accessibilityLabel(
                    "Background activity: \(compactToolbarStatusText(workflow: workflow, isDownloadingModel: isDownloadingModel, modelDownloadProgress: modelDownloadProgress, isScanning: isScanning, allFinishedFailed: allFinishedFailed))"
                )

                if isDownloadingModel || isScanning || hasActiveOrQueuedMerge {
                    Button {
                        if isDownloadingModel {
                            wildlifeStore.cancelModelPackOperation()
                        }
                        if isScanning {
                            state.cancelWildlifeScan()
                        }
                        if hasActiveOrQueuedMerge {
                            workflow.cancelAllActiveAndQueuedJobs(state: state)
                        }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .help(
                        cancelButtonHelpText(
                            isDownloadingModel: isDownloadingModel,
                            isScanning: isScanning,
                            hasActiveOrQueuedMerge: hasActiveOrQueuedMerge
                        )
                    )
                    .accessibilityLabel(
                        cancelButtonAccessibilityLabel(
                            isDownloadingModel: isDownloadingModel,
                            isScanning: isScanning,
                            hasActiveOrQueuedMerge: hasActiveOrQueuedMerge
                        )
                    )
                } else if hasFinishedMerge {
                    Button {
                        workflow.clearFinishedJobs()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .help("Dismiss completed merge status")
                    .accessibilityLabel("Dismiss completed merge status")
                }
            } else {
                Button {
                    if state.modelPackStatus.isReady {
                        state.scanUnscannedWildlife(automaticBackground: false)
                    } else if !isDownloadingModel {
                        wildlifeStore.isModelPackPromptPresented = true
                    }
                } label: {
                    Label("Identify Wildlife", systemImage: "sparkles")
                }
                .labelStyle(.iconOnly)
                .disabled(state.groups.isEmpty)
                .help("Identify wildlife species & families in current view (⌥⇧⌘I)")
                .accessibilityLabel("Identify Wildlife")
            }
        }
        .popover(isPresented: activityPopoverBinding, arrowEdge: .bottom) {
            unifiedActivityPopoverContent(
                workflow: workflow,
                wildlifeStore: wildlifeStore,
                isDownloadingModel: isDownloadingModel,
                modelDownloadProgress: modelDownloadProgress,
                modelDownloadStage: modelDownloadStage
            )
        }
    }

    private func isModelPackDownloading(wildlifeStore: WildlifePreferencesStore) -> Bool {
        if wildlifeStore.isManagingModelPack { return true }
        if case .installing = state.modelPackStatus { return true }
        return false
    }

    private func activeModelDownloadProgress(wildlifeStore: WildlifePreferencesStore) -> Double {
        if case let .installing(_, progress) = state.modelPackStatus {
            return max(0.0, min(1.0, progress))
        }
        return max(0.0, min(1.0, wildlifeStore.downloadProgressFraction))
    }

    private func activeModelDownloadStage() -> String {
        if case let .installing(stage, _) = state.modelPackStatus {
            return stage
        }
        return "Downloading Wildlife Model"
    }

    private func cancelButtonHelpText(
        isDownloadingModel: Bool,
        isScanning: Bool,
        hasActiveOrQueuedMerge: Bool
    ) -> String {
        if isDownloadingModel && !isScanning && !hasActiveOrQueuedMerge {
            return "Cancel wildlife model download"
        }
        if isScanning && !isDownloadingModel && !hasActiveOrQueuedMerge {
            return "Stop wildlife identification"
        }
        if hasActiveOrQueuedMerge && !isDownloadingModel && !isScanning {
            return "Cancel all active and queued background merges"
        }
        return "Cancel all active background tasks"
    }

    private func cancelButtonAccessibilityLabel(
        isDownloadingModel: Bool,
        isScanning: Bool,
        hasActiveOrQueuedMerge: Bool
    ) -> String {
        if isDownloadingModel && !isScanning && !hasActiveOrQueuedMerge {
            return "Cancel wildlife model download"
        }
        if isScanning && !isDownloadingModel && !hasActiveOrQueuedMerge {
            return "Stop wildlife identification"
        }
        return "Cancel background activity"
    }

    @ViewBuilder
    private func activeLeadingIndicator(
        workflow: ContextualWorkflowController,
        isDownloadingModel: Bool,
        modelDownloadProgress: Double,
        isScanning: Bool,
        allFinishedFailed: Bool
    ) -> some View {
        if let activeMerge = workflow.activeJob {
            progressRing(fraction: activeMerge.progressFraction)
        } else if isDownloadingModel {
            progressRing(fraction: modelDownloadProgress)
        } else if isScanning {
            if state.wildlifeScanCompletedCount == 0 {
                ProgressView()
                    .controlSize(.mini)
                    .frame(width: 16, height: 16)
            } else {
                progressRing(fraction: state.wildlifeScanProgressFraction)
            }
        } else if workflow.hasActiveOrQueuedJobs {
            ProgressView()
                .controlSize(.mini)
                .frame(width: 16, height: 16)
        } else {
            Image(systemName: allFinishedFailed ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(allFinishedFailed ? Color.orange : Color.green)
        }
    }

    private func progressRing(fraction: Double) -> some View {
        ZStack {
            Circle()
                .stroke(Color.primary.opacity(0.18), lineWidth: 2.2)
            Circle()
                .trim(from: 0, to: max(0.05, fraction))
                .stroke(
                    Color.accentColor,
                    style: StrokeStyle(lineWidth: 2.2, lineCap: .round)
                )
                .rotationEffect(.degrees(-90))
        }
        .frame(width: 16, height: 16)
    }

    private func compactToolbarStatusText(
        workflow: ContextualWorkflowController,
        isDownloadingModel: Bool,
        modelDownloadProgress: Double,
        isScanning: Bool,
        allFinishedFailed: Bool
    ) -> String {
        if let activeMerge = workflow.activeJob {
            let percent = Int((activeMerge.progressFraction * 100.0).rounded())
            return "\(percent)%"
        }
        if isDownloadingModel {
            let percent = Int((modelDownloadProgress * 100.0).rounded())
            return "\(percent)%"
        }
        if isScanning {
            if state.wildlifeScanTotalCount > 0 {
                return "\(state.wildlifeScanCompletedCount)/\(state.wildlifeScanTotalCount)"
            }
            return "…"
        }
        if workflow.hasActiveOrQueuedJobs {
            return "\(workflow.queuedJobCount) queued"
        }
        if allFinishedFailed {
            return "Failed"
        }
        let completedCount = workflow.finishedJobs.reduce(into: 0) { count, job in
            if case .completed = job.state {
                count += 1
            }
        }
        return completedCount > 1 ? "\(completedCount) Done" : "Done"
    }

    /// Builds the unified Background Activity popover containing Wildlife Model download,
    /// Wildlife Identification, and active/queued/completed Focus Stack and Panorama merges.
    ///
    /// Args:
    ///   workflow: Shared `ContextualWorkflowController` for the current `KestrelAppState`.
    ///   wildlifeStore: Shared `WildlifePreferencesStore` for model-pack download state and cancellation.
    ///   isDownloadingModel: Whether a model-pack download or local import is currently active.
    ///   modelDownloadProgress: Clamped `[0, 1]` download/install progress fraction.
    ///   modelDownloadStage: Concise stage label shown below the linear progress bar.
    ///
    /// Returns:
    ///   A 330 pt popover view displaying model download, wildlife scan progress, and merge queue status.
    private func unifiedActivityPopoverContent(
        workflow: ContextualWorkflowController,
        wildlifeStore: WildlifePreferencesStore,
        isDownloadingModel: Bool,
        modelDownloadProgress: Double,
        modelDownloadStage: String
    ) -> some View {
        let activeJob = workflow.activeJob
        let queuedJobs = workflow.queuedJobs
        let finishedJobs = workflow.finishedJobs
        let sightings = state.wildlifeScanSightingsFoundCount
        let sightingNoun = sightings == 1 ? "sighting" : "sightings"

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Background Activity", systemImage: "sparkles")
                    .font(.headline)
                Spacer()
                if !finishedJobs.isEmpty {
                    Button("Clear Done") {
                        workflow.clearFinishedJobs()
                    }
                    .buttonStyle(.borderless)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                }
            }

            if isDownloadingModel {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Label("Wildlife Model", systemImage: "arrow.down.circle")
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        Text("\(Int((modelDownloadProgress * 100.0).rounded()))%")
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.secondary)
                    }

                    ProgressView(value: modelDownloadProgress)
                        .progressViewStyle(.linear)

                    Text(modelDownloadStage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    HStack {
                        Spacer()
                        Button("Cancel") {
                            wildlifeStore.cancelModelPackOperation()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            } else if state.isScanningWildlife {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Label("Wildlife Identification", systemImage: "sparkles")
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        Text("\(Int((state.wildlifeScanProgressFraction * 100).rounded()))%")
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.secondary)
                    }

                    ProgressView(value: state.wildlifeScanProgressFraction)
                        .progressViewStyle(.linear)

                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(state.wildlifeScanCompletedCount) of \(state.wildlifeScanTotalCount) groups · \(sightings) \(sightingNoun)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.primary)

                        Text("Estimated time remaining: \(state.formattedWildlifeScanETA ?? "Calculating…")")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }

                    HStack {
                        Spacer()
                        Button("Stop") {
                            state.cancelWildlifeScan()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            } else {
                HStack(spacing: 8) {
                    Label("Wildlife Identification", systemImage: "sparkles")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Run Wildlife Scan") {
                        if state.modelPackStatus.isReady {
                            state.scanUnscannedWildlife(automaticBackground: false)
                        } else {
                            state.showWildlifeProgressPopover = false
                            wildlifeStore.isModelPackPromptPresented = true
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(state.groups.isEmpty)
                }
            }

            if workflow.hasVisibleToolbarPill {
                Divider()

                if let active = activeJob {
                    activeJobCard(active, workflow: workflow)
                }

                if !queuedJobs.isEmpty {
                    if activeJob != nil {
                        Divider()
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Queued (\(queuedJobs.count))")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)

                        ForEach(queuedJobs, id: \.id) { job in
                            queuedJobRow(job, workflow: workflow)
                        }
                    }
                }

                if !finishedJobs.isEmpty {
                    if activeJob != nil || !queuedJobs.isEmpty {
                        Divider()
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Completed")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)

                        ForEach(finishedJobs, id: \.id) { job in
                            finishedJobRow(job, workflow: workflow)
                        }
                    }
                }
            }

            if let mastersAlbum = state.photosAlbums.first(where: { $0.title == "Kestrel Masters" }) {
                Divider()

                Button {
                    state.showWildlifeProgressPopover = false
                    state.clearAllFilters()
                    state.openPhotosAlbum(mastersAlbum)
                    state.workspaceMode = .gallery
                } label: {
                    HStack(spacing: 8) {
                        Label("Open \"Kestrel Masters\" Album", systemImage: "photo.stack")
                            .font(.caption.weight(.semibold))
                        Spacer()
                        Text("\(mastersAlbum.estimatedCount)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Browse all automatically saved Focus Stack and Panorama masters in Apple Photos")
            }
        }
        .padding(14)
        .frame(width: 330)
    }

    private func activeJobCard(
        _ job: BackgroundMergeJob,
        workflow: ContextualWorkflowController
    ) -> some View {
        let thumbnail = job.primaryAssetID.flatMap { state.thumbnails[$0] }
        let percent = Int((job.progressFraction * 100.0).rounded())

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Group {
                    if let thumbnail {
                        Image(decorative: thumbnail, scale: 1.0)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    } else {
                        ZStack {
                            Color.primary.opacity(0.08)
                            Image(systemName: job.kind.systemImage)
                                .font(.system(size: 16, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(width: 40, height: 40)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text(job.title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)

                    HStack(spacing: 5) {
                        Text("\(percent)%")
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.primary)
                        if let eta = workflow.formattedActiveETA {
                            Text("· \(eta)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Spacer(minLength: 0)
            }

            ProgressView(value: job.progressFraction)
                .progressViewStyle(.linear)

            HStack(spacing: 8) {
                Text(job.stageSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                Button("View") {
                    state.jumpToMergedGroup(
                        groupID: job.groupID,
                        primaryAssetID: job.primaryAssetID
                    )
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.mini)

                Button("Cancel") {
                    workflow.cancelJob(id: job.id, state: state)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }
        }
    }

    private func queuedJobRow(
        _ job: BackgroundMergeJob,
        workflow: ContextualWorkflowController
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: job.kind.systemImage)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 14)

            VStack(alignment: .leading, spacing: 1) {
                Text(job.title)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                Text("Queued")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 4)

            Button("View") {
                state.jumpToMergedGroup(
                    groupID: job.groupID,
                    primaryAssetID: job.primaryAssetID
                )
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)

            Button {
                workflow.cancelJob(id: job.id, state: state)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help("Remove \(job.title) from queue")
            .accessibilityLabel("Cancel queued \(job.title)")
        }
    }

    private func finishedJobRow(
        _ job: BackgroundMergeJob,
        workflow: ContextualWorkflowController
    ) -> some View {
        let isFailed: Bool = {
            if case .failed = job.state { return true }
            return false
        }()
        let isSaved = workflow.savedMasterGroupIDs.contains(job.groupID)

        return HStack(spacing: 8) {
            Button {
                state.jumpToMergedGroup(
                    groupID: job.groupID,
                    primaryAssetID: job.primaryAssetID
                )
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: isFailed ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(isFailed ? Color.orange : Color.green)
                        .frame(width: 14)

                    VStack(alignment: .leading, spacing: 1) {
                        Text(job.title)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text(isSaved && !isFailed ? "\(job.stageSummary) · Saved" : job.stageSummary)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button("View") {
                state.jumpToMergedGroup(
                    groupID: job.groupID,
                    primaryAssetID: job.primaryAssetID
                )
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .help("Jump directly to this merged result in Loupe")
        }
    }
}

// MARK: - Sidebar Staged Apple Photos Trash Row & Popover

/// Apple Photos–style sidebar row surfacing staged Apple Photos deletions right inside
/// `Media Groups` with a trailing popover for restoring individual items and an inline
/// one-click `Empty…` batch commit control.
///
/// Designed per Apple's Human Interface Guidelines
/// (https://developer.apple.com/design/human-interface-guidelines).
private struct StagedTrashSidebarRow: View {
    @Bindable var state: KestrelAppState

    var body: some View {
        let count = state.stagedPhotoDeletionCount
        let photoNoun = count == 1 ? "photo" : "photos"

        HStack(spacing: 6) {
            Button {
                state.showStagedTrashPopover.toggle()
            } label: {
                HStack {
                    Label {
                        Text("Staged Trash")
                    } icon: {
                        if state.isCommittingStagedDeletions {
                            ProgressView()
                                .controlSize(.mini)
                        } else {
                            Image(systemName: "trash")
                                .foregroundStyle(.red)
                        }
                    }
                    Spacer()
                    Text("\(count)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Inspect or restore \(count) staged Apple Photos \(count == 1 ? "deletion" : "deletions")")
            .accessibilityLabel("Staged Trash: \(count) \(photoNoun)")

            Button("Empty…") {
                state.triggerCommitStagedPhotoDeletions()
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .disabled(state.isCommittingStagedDeletions)
            .help("Delete all \(count) staged photos from Apple Photos in 1 prompt (⇧⌘⌫)")
            .accessibilityLabel("Empty Staged Trash")
        }
        .popover(isPresented: $state.showStagedTrashPopover, arrowEdge: .trailing) {
            stagedTrashPopoverContent(count: count)
        }
    }

    /// Builds the staged trash review and single-batch commit popover content.
    ///
    /// Args:
    ///   count: Current number of staged Apple Photos deletion records.
    ///
    /// Returns:
    ///   A 320 pt popover listing staged filenames with per-item restore, Restore All, and destructive batch commit.
    private func stagedTrashPopoverContent(count: Int) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Staged Trash (\(count))", systemImage: "trash")
                    .font(.headline)
                Spacer()
                Button("Restore All") {
                    state.restoreStagedPhotoDeletions()
                }
                .buttonStyle(.borderless)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .disabled(state.isCommittingStagedDeletions)
            }

            Text("Removed instantly from Kestrel so you can cull without interruptions. Commit once to move all staged photos to Apple Photos Recently Deleted.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(state.stagedPhotoDeletions) { record in
                        HStack(spacing: 8) {
                            Text(record.filename)
                                .font(.caption.monospaced())
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 4)
                            Button("Restore") {
                                state.restoreStagedPhotoDeletions(assetIDs: [record.assetID])
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                            .disabled(state.isCommittingStagedDeletions)
                        }
                    }
                }
            }
            .frame(maxHeight: 190)

            Divider()

            Button(role: .destructive) {
                state.triggerCommitStagedPhotoDeletions()
            } label: {
                Label(
                    "Delete \(count) \(count == 1 ? "Photo" : "Photos") from Library…",
                    systemImage: "trash.fill"
                )
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .disabled(state.isCommittingStagedDeletions)
        }
        .padding(14)
        .frame(width: 320)
    }
}

// MARK: - Native AppKit NSSearchField Bridge (`⌘F`, Zero `@State` Macros)

private struct ToolbarSearchField: NSViewRepresentable {
    @Binding var text: String
    @Binding var isFocused: Bool
    var focusTrigger: UInt64
    var placeholder: String
    var tooltip: String? = nil
    var onActiveQueryTyped: (() -> Void)?

    @MainActor
    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var parent: ToolbarSearchField
        var lastFocusTrigger: UInt64
        var isUpdatingFromSwiftUI: Bool = false

        init(parent: ToolbarSearchField) {
            self.parent = parent
            self.lastFocusTrigger = parent.focusTrigger
        }

        @objc func searchFieldAction(_ sender: NSSearchField) {
            guard !isUpdatingFromSwiftUI else { return }
            let updated = sender.stringValue
            if parent.text != updated {
                parent.text = updated
            }
            if !updated.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                parent.onActiveQueryTyped?()
            }
        }

        func controlTextDidBeginEditing(_ obj: Notification) {
            if !parent.isFocused {
                parent.isFocused = true
            }
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            if parent.isFocused {
                parent.isFocused = false
            }
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSSearchField, !isUpdatingFromSwiftUI else { return }
            let updated = field.stringValue
            if parent.text != updated {
                parent.text = updated
            }
            if !updated.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                parent.onActiveQueryTyped?()
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                control.window?.makeFirstResponder(nil)
                return true
            }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                if !control.stringValue.isEmpty {
                    control.stringValue = ""
                    parent.text = ""
                    return true
                }
                control.window?.makeFirstResponder(nil)
                return true
            }
            return false
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField(frame: .zero)
        field.placeholderString = placeholder
        field.toolTip = tooltip
        field.stringValue = text
        field.delegate = context.coordinator
        field.target = context.coordinator
        field.action = #selector(Coordinator.searchFieldAction(_:))
        field.sendsSearchStringImmediately = true
        field.sendsWholeSearchString = false
        field.controlSize = .regular
        field.setAccessibilityLabel("Search photos")
        return field
    }

    func updateNSView(_ nsView: NSSearchField, context: Context) {
        context.coordinator.parent = self
        if nsView.placeholderString != placeholder {
            nsView.placeholderString = placeholder
        }
        if nsView.toolTip != tooltip {
            nsView.toolTip = tooltip
        }
        if nsView.stringValue != text {
            context.coordinator.isUpdatingFromSwiftUI = true
            nsView.stringValue = text
            context.coordinator.isUpdatingFromSwiftUI = false
        }
        if context.coordinator.lastFocusTrigger != focusTrigger {
            context.coordinator.lastFocusTrigger = focusTrigger
            if let window = nsView.window {
                window.makeFirstResponder(nsView)
                nsView.selectText(nil)
            } else {
                DispatchQueue.main.async { [weak nsView] in
                    guard let nsView, let window = nsView.window else { return }
                    window.makeFirstResponder(nsView)
                    nsView.selectText(nil)
                }
            }
        }
    }
}

// MARK: - Clean Apple Photos–Style Collapsible Sidebar (Isolated from Arrow-Key Scrubbing)

private struct KestrelSidebarView: View {
    private static let sidebarSmartFilters: [GroupFilter] = [
        .all, .favorites, .bursts, .focusStacks, .panoramas
    ]

    @Bindable var state: KestrelAppState

    private func shouldShowSidebarMediaGroupRow(_ filter: GroupFilter, count: Int) -> Bool {
        if state.groupFilter == filter {
            return true
        }
        switch filter {
        case .all, .bursts, .focusStacks, .panoramas:
            return true
        case .favorites, .singles:
            return count > 0
        }
    }

    var body: some View {
        List {
            Section(isExpanded: $state.isPhotosSectionExpanded) {
                if state.photosAccess.canRead {
                    ForEach(state.photosAlbums) { album in
                        let isActive = state.activeSource == .photosAlbum(album)
                        Button {
                            if isActive {
                                state.clearAllFilters()
                            } else {
                                state.clearAllFilters()
                                state.openPhotosAlbum(album)
                            }
                        } label: {
                            HStack {
                                Label(album.title, systemImage: album.systemImage)
                                    .fontWeight(isActive ? .semibold : .regular)
                                Spacer()
                                Text("\(album.estimatedCount)")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(isActive ? Color.accentColor.opacity(0.16) : Color.clear)
                        .accessibilityLabel("\(album.title) album, \(album.estimatedCount) items")
                    }
                } else {
                    HStack(spacing: 8) {
                        if state.photosAccess == .denied {
                            Button("Open Privacy Settings…") {
                                state.openPhotosPrivacySettings()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        } else if state.photosAccess == .restricted {
                            Text("Photos Access Restricted")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            Button("Connect Photos…") {
                                Task { await state.connectPhotosLibrary() }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                    .padding(.vertical, 2)
                }
            } header: {
                HStack {
                    Text("Apple Photos")
                    if state.isRefreshingAlbums {
                        Spacer()
                        ProgressView().controlSize(.mini)
                    }
                }
            }

            Section(isExpanded: $state.isFoldersSectionExpanded) {
                if state.recentFolders.isEmpty {
                    Button {
                        state.promptOpenFolder()
                    } label: {
                        Label("Open Shoot Folder…", systemImage: "folder.badge.plus")
                            .foregroundStyle(.secondary)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Open a local RAW shoot folder (⌘O)")
                    .accessibilityLabel("Open Shoot Folder")
                } else {
                    ForEach(state.recentFolders, id: \.self) { folder in
                        let isActive = state.activeSource == .localFolder(folder)
                        Button {
                            if isActive {
                                state.clearAllFilters()
                            } else {
                                state.clearAllFilters()
                                state.openFolder(folder)
                            }
                        } label: {
                            Label(folder.lastPathComponent, systemImage: "folder")
                                .fontWeight(isActive ? .semibold : .regular)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(isActive ? Color.accentColor.opacity(0.16) : Color.clear)
                    }
                }
            } header: {
                HStack {
                    Text("Folders")
                    Spacer()
                    Button {
                        state.promptOpenFolder()
                    } label: {
                        Image(systemName: "plus.circle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Open a local RAW shoot folder (⌘O)")
                    .accessibilityLabel("Open Shoot Folder")
                }
            }

            if !state.groups.isEmpty || state.stagedPhotoDeletionCount > 0 {
                Section("Media Groups") {
                    if !state.groups.isEmpty {
                        ForEach(Self.sidebarSmartFilters) { filter in
                            let count = state.groupCount(for: filter)
                            if shouldShowSidebarMediaGroupRow(filter, count: count) {
                                let isSelected = state.groupFilter == filter
                                Button {
                                    if filter == .all {
                                        if state.groupFilter == .all {
                                            state.clearAllFilters()
                                        } else {
                                            state.groupFilter = .all
                                        }
                                    } else {
                                        state.groupFilter = isSelected ? .all : filter
                                    }
                                } label: {
                                    HStack {
                                        Label(filter.rawValue, systemImage: filter.systemImage)
                                            .fontWeight(isSelected ? .semibold : .regular)
                                        Spacer()
                                        Text("\(count)")
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .listRowBackground(isSelected ? Color.accentColor.opacity(0.16) : Color.clear)
                            }
                        }
                    }

                    if state.stagedPhotoDeletionCount > 0 {
                        StagedTrashSidebarRow(state: state)
                    }
                }
            }
        }
        .listStyle(.sidebar)
    }
}

// MARK: - Isolated Loupe Canvas, Contextual Workflow HUDs & Filmstrip

private struct KestrelLoupeColumnView: View {
    @Bindable var state: KestrelAppState

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Color(red: 0.118, green: 0.118, blue: 0.125)

                if state.isCompareModeActive && (state.selectedGroup?.count ?? 0) > 1 {
                    LoupeCompareView(state: state)
                } else if !state.assets.isEmpty || state.activeFrame != nil {
                    ZStack {
                        state.viewportProvider.makeViewport(
                            frame: state.activeFrame,
                            fallbackImage: state.activeFallbackImage,
                            zoomScale: $state.zoomScale,
                            panOffset: $state.panOffset,
                            drawableSize: $state.viewportDrawableSize,
                            exposureEV: state.exposureEV,
                            focusPeaking: state.showFocusPeaking,
                            accessibilityDescription: canvasAccessibilityLabel,
                            onDoubleClick: { state.toggleZoom100() },
                            onHighZoomRequested: { state.upgradeToFullSensorIfNeeded() }
                        )

                        MergedMasterCanvasOverlay(state: state)

                        if state.isSubjectHighlightActive {
                            WildlifeSubjectHighlightOverlay(state: state)
                        }
                    }
                    .task(id: "\(state.selectedGroupID ?? "")|\(state.selectedAssetID ?? "")") {
                        if let groupID = state.selectedGroupID,
                           let groupKind = state.selectedGroup?.kind,
                           groupKind == .panorama || groupKind == .focusBracket {
                            await state.hydrateLinkedMergedMaster(forGroupID: groupID, kind: groupKind)
                        }
                        if let assetID = state.selectedAssetID {
                            await state.hydrateLinkedMergedMaster(forAssetID: assetID)
                        }
                    }
                } else if state.isLoadingSource {
                    ProgressView()
                        .controlSize(.regular)
                } else if !state.isShowingLocalFolder
                            && (state.photosAccessState == .denied || state.photosAccessState == .restricted) {
                    photosAccessUnavailableCanvas(isRestricted: state.photosAccessState == .restricted)
                } else if state.photosAccessState == .notDetermined && !state.isShowingLocalFolder {
                    welcomeOnboardingCanvas
                } else {
                    emptyOnboardingCanvas
                }

                if state.isDropTargeted {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2.5, dash: [8, 6]))
                        .padding(12)
                        .allowsHitTesting(false)
                }

                // Quiet top-right pill ONLY when fetching an offloaded RAW over iCloud network.
                if let pct = state.downloadProgress {
                    VStack {
                        HStack {
                            Spacer()
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.small)
                                Text("Downloading \(Int((pct * 100).rounded()))%")
                                    .font(.caption.monospacedDigit())
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(.ultraThinMaterial, in: Capsule())
                            .padding(12)
                        }
                        Spacer()
                    }
                }

                // Bottom-center floating HUD stack (Contextual Focus Stack / Panorama / Burst HUD + transient feedback).
                if !state.isCompareModeActive {
                    VStack(spacing: 8) {
                        Spacer()

                        if let error = state.errorMessage {
                            errorCapsule(error)
                        } else if let hud = state.transientHUDMessage {
                            Text(hud)
                                .font(.caption.weight(.medium))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(.ultraThinMaterial, in: Capsule())
                                .allowsHitTesting(false)
                        } else if state.zoomScale > 1.05 {
                            Button {
                                state.resetViewportTransform()
                            } label: {
                                Text("\(state.formattedZoomPercentage) · Fit")
                                    .font(.caption.monospacedDigit().weight(.medium))
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 5)
                                    .background(.ultraThinMaterial, in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .help("Click to return to Fit View")
                        }

                        if !state.assets.isEmpty {
                            ContextualGroupWorkflowHUD(state: state)
                        }
                    }
                    .padding(.bottom, 12)
                }
            }
            .environment(\.colorScheme, .dark)
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if state.displayedFilmstripAssets.count > 1 {
                Divider()
                FilmstripView(state: state)
            }
        }
        .frame(minWidth: 540, minHeight: 420)
    }

    private func photosAccessUnavailableCanvas(isRestricted: Bool) -> some View {
        ContentUnavailableView {
            Label(
                isRestricted ? "Apple Photos Access Restricted" : "Apple Photos Access Is Off",
                systemImage: "lock.shield"
            )
        } description: {
            Text(
                isRestricted
                    ? "Kestrel needs Photos access to browse your library, group bursts, and save merged masters. Your original RAW files are never modified. Photos access on this Mac is restricted by Screen Time or device management (MDM). You can also open a local folder or SD card instead."
                    : "Kestrel needs Photos access to browse your library, group bursts, and save merged masters. Your original RAW files are never modified. You can also open a local folder or SD card instead."
            )
        } actions: {
            VStack(spacing: 10) {
                HStack(spacing: 12) {
                    if !isRestricted {
                        Button("Open Privacy & Security Settings") {
                            state.openPhotosPrivacySettings()
                        }
                        .buttonStyle(.borderedProminent)

                        Button("Open Folder or SD Card…") {
                            state.promptOpenFolder()
                        }
                        .buttonStyle(.bordered)
                    } else {
                        Button("Open Folder or SD Card…") {
                            state.promptOpenFolder()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }

                Button("Retry Access Check") {
                    state.retryPhotosAccessCheck()
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .foregroundStyle(.secondary)
            }
        }
    }

    private var welcomeOnboardingCanvas: some View {
        ContentUnavailableView {
            Label("Open a Shoot to Begin", systemImage: "camera.aperture")
        } description: {
            Text("Original RAW files are never modified. You can download the offline wildlife model anytime in Settings (⌘,).")
        } actions: {
            HStack(spacing: 12) {
                Button("Open Apple Photos") {
                    Task { await state.connectPhotosLibrary() }
                }
                .buttonStyle(.borderedProminent)

                Button("Open Folder or SD Card…") {
                    state.promptOpenFolder()
                }
                .buttonStyle(.bordered)
            }
        }
    }

    private var emptyOnboardingCanvas: some View {
        ContentUnavailableView {
            Label("Open a Shoot to Begin", systemImage: "camera.aperture")
        } description: {
            Text("Drop a RAW shoot folder onto this window, or connect your Apple Photos library.")
        } actions: {
            HStack(spacing: 12) {
                Button("Open Shoot Folder…") {
                    state.promptOpenFolder()
                }
                .buttonStyle(.borderedProminent)

                if !state.photosAccess.canRead && state.photosAccess != .restricted {
                    if state.photosAccess == .denied {
                        Button("Open Privacy Settings…") {
                            state.openPhotosPrivacySettings()
                        }
                        .buttonStyle(.bordered)
                    } else {
                        Button("Connect Apple Photos") {
                            Task { await state.connectPhotosLibrary() }
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
        }
    }

    private func errorCapsule(_ error: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
            Text(error)
                .font(.caption)
                .lineLimit(2)
            if state.photosAccess == .denied {
                Button("Open Settings") {
                    state.openSystemPhotosPrivacySettings()
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }
            Button {
                state.dismissError()
            } label: {
                Image(systemName: "xmark.circle.fill")
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss error")
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.red.opacity(0.86), in: Capsule())
    }

    private var canvasAccessibilityLabel: String {
        guard let asset = state.selectedAsset else { return "Empty photo canvas" }
        let format = asset.metadata.isRAW ? "Camera RAW" : "Image"
        return asset.isFavorite ? "\(asset.filename), \(format), favorited" : "\(asset.filename), \(format)"
    }
}

// MARK: - Zoom/Pan-Synchronized Wildlife Subject Bounding Box & Species Callout Overlay

/// Layer-backed AppKit `NSView` that renders the wildlife subject bounding box, corner brackets, and
/// species callout pill directly above `InteractiveMTKView`'s `.rgba16Float` `CAMetalLayer`, passing
/// all canvas drag/scroll/magnify/double-click events straight through except clicks on the pill's dismiss (`×`) target.
private final class SubjectHighlightOverlayNSView: NSView {
    struct Configuration: Equatable {
        let commonName: String
        let secondaryLabel: String?
        let confidencePercent: Int?
        let normalizedBox: NormalizedBoundingBox?
        let isDetecting: Bool
        let fitScale: SIMD2<Float>
        let zoomScale: Float
        let panOffset: SIMD2<Float>
    }

    var configuration: Configuration? {
        didSet {
            if configuration != oldValue {
                updateAccessibilityMetadata()
                needsDisplay = true
            }
        }
    }
    var onDismiss: (() -> Void)?
    private var dismissHitRect: NSRect = .zero

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.zPosition = 1000
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func updateAccessibilityMetadata() {
        if let cfg = configuration {
            setAccessibilityElement(true)
            setAccessibilityRole(.group)
            setAccessibilityLabel("Subject highlight: \(cfg.commonName)")
        } else {
            setAccessibilityElement(false)
            setAccessibilityLabel(nil)
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = superview != nil ? convert(point, from: superview) : point
        if !dismissHitRect.isEmpty && dismissHitRect.insetBy(dx: -4, dy: -4).contains(local) {
            return self
        }
        return nil
    }

    override func mouseDown(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        if !dismissHitRect.isEmpty && dismissHitRect.insetBy(dx: -4, dy: -4).contains(local) {
            onDismiss?()
        } else {
            super.mouseDown(with: event)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        dismissHitRect = .zero
        guard bounds.width >= 8, bounds.height >= 8,
              let cfg = configuration,
              let ctx = NSGraphicsContext.current?.cgContext else {
            return
        }

        let cyanColor = NSColor(srgbRed: 0.16, green: 0.88, blue: 1.0, alpha: 0.96)
        let darkHalo = NSColor.black.withAlphaComponent(0.62)

        if let box = cfg.normalizedBox {
            let projectToView: (Double, Double) -> CGPoint = { u, v in
                let quadX = Float(2.0 * u - 1.0)
                let quadY = Float(1.0 - 2.0 * v)
                let ndcX = quadX * cfg.fitScale.x * cfg.zoomScale + cfg.panOffset.x
                let ndcY = quadY * cfg.fitScale.y * cfg.zoomScale + cfg.panOffset.y
                return CGPoint(
                    x: CGFloat(0.5 * (ndcX + 1.0)) * self.bounds.width,
                    y: CGFloat(0.5 * (1.0 - ndcY)) * self.bounds.height
                )
            }

            let topLeft = projectToView(box.x, box.y)
            let bottomRight = projectToView(box.x + box.width, box.y + box.height)
            let rawRect = CGRect(
                x: min(topLeft.x, bottomRight.x),
                y: min(topLeft.y, bottomRight.y),
                width: max(28, abs(bottomRight.x - topLeft.x)),
                height: max(28, abs(bottomRight.y - topLeft.y))
            )
            let clampedRect = rawRect.intersection(bounds.insetBy(dx: 3, dy: 3))
            let rect = clampedRect.width >= 20 && clampedRect.height >= 20 ? clampedRect : rawRect
            let cornerRadius: CGFloat = 11.0

            ctx.saveGState()
            // Subtle interior tint + dark outer halo + bright cyan rounded border:
            let boxPath = CGPath(
                roundedRect: rect,
                cornerWidth: cornerRadius,
                cornerHeight: cornerRadius,
                transform: nil
            )
            ctx.addPath(boxPath)
            ctx.setFillColor(cyanColor.withAlphaComponent(0.06).cgColor)
            ctx.fillPath()

            ctx.addPath(boxPath)
            ctx.setStrokeColor(darkHalo.cgColor)
            ctx.setLineWidth(4.6)
            ctx.strokePath()

            ctx.addPath(boxPath)
            ctx.setStrokeColor(cyanColor.cgColor)
            ctx.setLineWidth(2.2)
            ctx.strokePath()

            // Crisp corner viewfinder accents:
            let bracketLen = min(22.0, max(10.0, min(rect.width, rect.height) * 0.16))
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.95).cgColor)
            ctx.setLineWidth(2.8)
            ctx.setLineCap(.round)

            let corners: [(CGPoint, CGFloat, CGFloat)] = [
                (CGPoint(x: rect.minX, y: rect.minY), 1, 1),
                (CGPoint(x: rect.maxX, y: rect.minY), -1, 1),
                (CGPoint(x: rect.minX, y: rect.maxY), 1, -1),
                (CGPoint(x: rect.maxX, y: rect.maxY), -1, -1)
            ]
            for (pt, sx, sy) in corners {
                ctx.move(to: CGPoint(x: pt.x + sx * cornerRadius, y: pt.y))
                ctx.addLine(to: CGPoint(x: pt.x + sx * (cornerRadius + bracketLen), y: pt.y))
                ctx.move(to: CGPoint(x: pt.x, y: pt.y + sy * cornerRadius))
                ctx.addLine(to: CGPoint(x: pt.x, y: pt.y + sy * (cornerRadius + bracketLen)))
            }
            ctx.strokePath()
            ctx.restoreGState()

            drawCalloutPill(in: ctx, cfg: cfg, anchorRect: rect, cyanColor: cyanColor)
        } else if cfg.isDetecting {
            let placeholderAnchor = CGRect(x: bounds.midX - 60, y: 54, width: 120, height: 2)
            drawCalloutPill(
                in: ctx,
                cfg: Configuration(
                    commonName: "Locating \(cfg.commonName)…",
                    secondaryLabel: nil,
                    confidencePercent: nil,
                    normalizedBox: nil,
                    isDetecting: true,
                    fitScale: cfg.fitScale,
                    zoomScale: cfg.zoomScale,
                    panOffset: cfg.panOffset
                ),
                anchorRect: placeholderAnchor,
                cyanColor: cyanColor
            )
        }
    }

    private func drawCalloutPill(
        in ctx: CGContext,
        cfg: Configuration,
        anchorRect: CGRect,
        cyanColor: NSColor
    ) {
        let primaryAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12.5, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let secondaryAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFontManager.shared.convert(
                NSFont.systemFont(ofSize: 11.5, weight: .regular),
                toHaveTrait: .italicFontMask
            ),
            .foregroundColor: NSColor(white: 0.80, alpha: 1.0)
        ]
        let confAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11.0, weight: .medium),
            .foregroundColor: cyanColor
        ]

        let combined = NSMutableAttributedString(string: cfg.commonName, attributes: primaryAttrs)
        if let sec = cfg.secondaryLabel, !sec.isEmpty {
            combined.append(NSAttributedString(string: "  \(sec)", attributes: secondaryAttrs))
        }
        if let pct = cfg.confidencePercent {
            combined.append(NSAttributedString(string: "  \(pct)%", attributes: confAttrs))
        }

        let maxTextWidth = max(120.0, bounds.width - 84.0)
        var textSize = combined.size()
        if textSize.width > maxTextWidth {
            textSize.width = maxTextWidth
        }

        let padX: CGFloat = 12.0
        let closeCircleSize: CGFloat = 15.0
        let gapToClose: CGFloat = 8.0
        let pillHeight: CGFloat = 28.0
        let pillWidth = min(bounds.width - 20.0, ceil(textSize.width) + padX * 2 + gapToClose + closeCircleSize)

        let clampedMidX = min(
            max(10.0 + pillWidth * 0.5, anchorRect.midX),
            max(10.0 + pillWidth * 0.5, bounds.width - 10.0 - pillWidth * 0.5)
        )
        let preferredTopY: CGFloat = anchorRect.minY >= (pillHeight + 14.0)
            ? (anchorRect.minY - pillHeight - 8.0)
            : min(bounds.height - pillHeight - 10.0, anchorRect.maxY + 8.0)
        let pillY = max(10.0, preferredTopY)
        let pillRect = CGRect(x: clampedMidX - pillWidth * 0.5, y: pillY, width: pillWidth, height: pillHeight)

        ctx.saveGState()
        let pillPath = CGPath(
            roundedRect: pillRect,
            cornerWidth: pillHeight * 0.5,
            cornerHeight: pillHeight * 0.5,
            transform: nil
        )
        ctx.setShadow(offset: CGSize(width: 0, height: 2), blur: 8, color: NSColor.black.withAlphaComponent(0.45).cgColor)
        ctx.addPath(pillPath)
        ctx.setFillColor(NSColor(white: 0.10, alpha: 0.88).cgColor)
        ctx.fillPath()
        ctx.restoreGState()

        ctx.saveGState()
        ctx.addPath(pillPath)
        ctx.setStrokeColor(cyanColor.withAlphaComponent(0.65).cgColor)
        ctx.setLineWidth(1.1)
        ctx.strokePath()
        ctx.restoreGState()

        let textRect = CGRect(
            x: pillRect.minX + padX,
            y: pillRect.minY + (pillHeight - ceil(textSize.height)) * 0.5 - 0.5,
            width: max(40.0, pillWidth - padX * 2 - gapToClose - closeCircleSize),
            height: ceil(textSize.height) + 2.0
        )
        combined.draw(with: textRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])

        let closeRect = CGRect(
            x: pillRect.maxX - padX - closeCircleSize,
            y: pillRect.minY + (pillHeight - closeCircleSize) * 0.5,
            width: closeCircleSize,
            height: closeCircleSize
        )
        dismissHitRect = closeRect

        ctx.saveGState()
        ctx.setFillColor(NSColor(white: 1.0, alpha: 0.18).cgColor)
        ctx.fillEllipse(in: closeRect)
        ctx.setStrokeColor(NSColor(white: 0.90, alpha: 0.95).cgColor)
        ctx.setLineWidth(1.4)
        ctx.setLineCap(.round)
        let inset: CGFloat = 4.5
        ctx.move(to: CGPoint(x: closeRect.minX + inset, y: closeRect.minY + inset))
        ctx.addLine(to: CGPoint(x: closeRect.maxX - inset, y: closeRect.maxY - inset))
        ctx.move(to: CGPoint(x: closeRect.maxX - inset, y: closeRect.minY + inset))
        ctx.addLine(to: CGPoint(x: closeRect.minX + inset, y: closeRect.maxY - inset))
        ctx.strokePath()
        ctx.restoreGState()
    }
}

private struct SubjectHighlightNSViewRepresentable: NSViewRepresentable {
    let configuration: SubjectHighlightOverlayNSView.Configuration?
    let onDismiss: () -> Void

    func makeNSView(context: Context) -> SubjectHighlightOverlayNSView {
        let view = SubjectHighlightOverlayNSView(frame: .zero)
        view.configuration = configuration
        view.onDismiss = onDismiss
        return view
    }

    func updateNSView(_ nsView: SubjectHighlightOverlayNSView, context: Context) {
        nsView.onDismiss = onDismiss
        nsView.configuration = configuration
        if let superview = nsView.superview, superview.subviews.last !== nsView {
            // Ensure this AppKit overlay NSView always remains ordered above InteractiveMTKView.
            superview.addSubview(nsView, positioned: .above, relativeTo: nil)
        }
    }
}

/// Renders a refined, zoom/pan-synchronized rounded bounding frame and species callout pill
/// over the Loupe canvas using a top-ordered AppKit `NSView` above `MetalImageViewport` (`CAMetalLayer`).
///
/// Aligned with Apple's Human Interface Guidelines (https://developer.apple.com/design/human-interface-guidelines).
private struct WildlifeSubjectHighlightOverlay: View {
    @Bindable var state: KestrelAppState

    var body: some View {
        let configuration: SubjectHighlightOverlayNSView.Configuration? = {
            guard let asset = state.selectedAsset,
                  state.hasWildlifeSpecies(for: asset) else {
                return nil
            }
            let prediction = state.speciesPredictions[asset.id]
            guard let commonName = prediction?.primary.commonName ?? asset.speciesLabel ?? asset.speciesFamily,
                  !commonName.isEmpty else {
                return nil
            }
            let secondaryLabel: String? = {
                if let scientific = prediction?.primary.scientificName, !scientific.isEmpty {
                    return scientific
                }
                if let family = prediction?.primary.familyName ?? asset.speciesFamily,
                   !family.isEmpty,
                   family != commonName {
                    return family
                }
                return nil
            }()
            let confidencePercent: Int? = prediction.map {
                Int(($0.primary.confidence * 100.0).rounded())
            }
            let box = state.activeSubjectBoundingBox ?? state.resolvedSubjectBoundingBox(for: asset)
            guard box != nil || state.isDetectingSubjectBox else {
                return nil
            }
            return SubjectHighlightOverlayNSView.Configuration(
                commonName: commonName,
                secondaryLabel: secondaryLabel,
                confidencePercent: confidencePercent,
                normalizedBox: box,
                isDetecting: state.isDetectingSubjectBox,
                fitScale: state.currentAspectFitScale(),
                zoomScale: state.zoomScale,
                panOffset: state.panOffset
            )
        }()

        SubjectHighlightNSViewRepresentable(configuration: configuration) {
            state.isSubjectHighlightActive = false
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Native macOS Settings (`⌘,`) view aligned with Apple's Human Interface Guidelines.
public struct KestrelSettingsView: View {
    @Bindable var state: KestrelAppState

    /// Creates the macOS Settings scene content view.
    ///
    /// Args:
    ///   state: Shared `KestrelAppState` coordinator.
    public init(state: KestrelAppState) {
        self.state = state
    }

    public var body: some View {
        Form {
            Section("Grouping & Culling") {
                HStack {
                    Text("Max Burst Cadence Gap")
                    Slider(value: $state.burstMaxGapSeconds, in: 0.5...6.0, step: 0.5)
                    Text(String(format: "%.1fs", state.burstMaxGapSeconds))
                        .monospacedDigit()
                        .frame(width: 40, alignment: .trailing)
                }
            }

            Section("Apple Photos & Export") {
                Picker("Merged Master Format", selection: $state.preferredExportFormat) {
                    ForEach(ExportMasterFormat.allCases) { fmt in
                        Text(fmt.rawValue).tag(fmt)
                    }
                }
                Text("Original camera RAW files are never modified in place.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            TriageDeletionSettingsSection(state: state)

            WildlifeModelSettingsSection(state: state)
        }
        .formStyle(.grouped)
        .frame(width: 520, height: 560)
        .padding(8)
    }
}
