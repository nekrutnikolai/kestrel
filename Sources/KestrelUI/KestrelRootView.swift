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
        NavigationSplitView {
            KestrelSidebarView(state: state)
                .navigationSplitViewColumnWidth(min: 225, ideal: 255, max: 320)
        } detail: {
            detailWorkspace
                .transaction { tx in
                    tx.disablesAnimations = true
                    tx.animation = nil
                }
                .inspector(isPresented: $state.showInspector) {
                    InspectorView(state: state)
                        .inspectorColumnWidth(min: 255, ideal: 280, max: 350)
                }
        }
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                Button {
                    state.promptOpenFolder()
                } label: {
                    Label("Open Folder", systemImage: "folder.badge.plus")
                }
                .help("Open a local RAW shoot folder (⌘O)")
            }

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
            if state.workspaceMode == .loupe && !state.assets.isEmpty {
                ToolbarItem(id: "kestrel.loupeControls", placement: .secondaryAction) {
                    LoupeToolbarItemsView(state: state)
                }
            }

            if !state.assets.isEmpty {
                ToolbarItem(id: "kestrel.wildlifeIdentify", placement: .primaryAction) {
                    WildlifeToolbarStatusView(state: state)
                }

                ToolbarItem(id: "kestrel.search", placement: .primaryAction) {
                    ToolbarSearchField(
                        text: $state.searchQuery,
                        isFocused: $state.isSearchFieldFocused,
                        focusTrigger: state.searchFocusTrigger,
                        placeholder: "Search birds, plants, species, lens…"
                    ) {
                        if state.workspaceMode == .loupe {
                            state.isCompareModeActive = false
                            state.workspaceMode = .gallery
                        }
                    }
                    .frame(width: 215)
                }

                ToolbarItem(id: "kestrel.export", placement: .primaryAction) {
                    Button {
                        state.showExportPopover.toggle()
                    } label: {
                        Label("Export", systemImage: "square.and.arrow.up")
                    }
                    .help("Send Picks & Merged Masters to Apple Photos or Disk (⇧⌘E)")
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
                .help("Toggle Info Inspector (I or ⌥⌘I)")
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $state.isDropTargeted) { providers in
            handleDrop(providers)
        }
        .task {
            await state.bootstrap()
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

// MARK: - Isolated Loupe Toolbar Controls (Prevents Root & Sidebar Re-Evaluation on Arrow Scrub)

private struct LoupeToolbarItemsView: View {
    @Bindable var state: KestrelAppState

    var body: some View {
        if let selected = state.selectedAsset {
            HStack(spacing: 4) {
                Button {
                    state.toggleFavorite()
                } label: {
                    Label(
                        selected.isFavorite ? "Unfavorite" : "Favorite",
                        systemImage: selected.isFavorite ? "heart.fill" : "heart"
                    )
                    .foregroundStyle(selected.isFavorite ? Color.pink : Color.primary)
                }
                .labelStyle(.iconOnly)
                .help(selected.isFavorite ? "Unfavorite Photo (.)" : "Favorite Photo (.)")

                Toggle(isOn: $state.showFocusPeaking) {
                    Label("Focus Peaking", systemImage: "camera.metering.spot")
                }
                .labelStyle(.iconOnly)
                .help("Toggle Focus Peaking (F)")

                Button {
                    state.toggleZoom100()
                } label: {
                    Label(
                        state.zoomScale > 1.05 ? "Fit View" : "Actual Size 1:1",
                        systemImage: state.zoomScale > 1.05
                            ? "arrow.down.right.and.arrow.up.left"
                            : "plus.magnifyingglass"
                    )
                }
                .labelStyle(.iconOnly)
                .help("Toggle Fit / Actual Size 1:1 (Space or Z)")
            }
        }
    }
}

// MARK: - Top-Toolbar Wildlife Identification Control (Circular Ring + Rolling ETA + Popover)

private struct WildlifeToolbarStatusView: View {
    @Bindable var state: KestrelAppState

    var body: some View {
        let isScanning = state.isScanningWildlife
        let unscanned = isScanning ? 0 : state.unscannedWildlifeGroupCount

        // Stable single-root `HStack` + unconditional `.popover` without nested custom glass capsules
        // prevents macOS SwiftUI `glassEffect()` multi-update faults when `workspaceMode` switches mid-scan.
        HStack(spacing: 5) {
            Button {
                if isScanning {
                    state.showWildlifeProgressPopover.toggle()
                } else if unscanned > 0 {
                    state.scanUnscannedWildlife(automaticBackground: false)
                } else {
                    state.rescanAllWildlife()
                }
            } label: {
                HStack(spacing: 6) {
                    if isScanning {
                        progressRing
                        Text(statusLabelText)
                            .font(.caption.monospacedDigit().weight(.medium))
                            .lineLimit(1)
                    } else {
                        Image(systemName: "sparkles")
                            .font(.system(size: 12, weight: .medium))
                        Text("Identify")
                            .font(.subheadline.weight(.medium))
                    }
                }
                .padding(.horizontal, 4)
            }
            .help(
                isScanning
                    ? "Click to view wildlife identification progress details"
                    : (unscanned > 0
                        ? "Identify wildlife across \(unscanned) unscanned \(unscanned == 1 ? "group" : "groups") (⌥⇧⌘I)"
                        : "Re-identify wildlife across groups in view")
            )
            .accessibilityLabel(
                isScanning
                    ? "Wildlife identification progress: \(statusLabelText)"
                    : "Identify Wildlife"
            )

            if isScanning {
                Button {
                    state.cancelWildlifeScan()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Stop wildlife identification")
                .accessibilityLabel("Stop wildlife identification")
            }
        }
        .popover(isPresented: $state.showWildlifeProgressPopover, arrowEdge: .bottom) {
            wildlifeProgressPopoverContent
        }
    }

    @ViewBuilder
    private var progressRing: some View {
        if state.wildlifeScanCompletedCount == 0 {
            ProgressView()
                .controlSize(.mini)
                .frame(width: 16, height: 16)
        } else {
            ZStack {
                Circle()
                    .stroke(Color.primary.opacity(0.18), lineWidth: 2.2)
                Circle()
                    .trim(from: 0, to: max(0.04, state.wildlifeScanProgressFraction))
                    .stroke(
                        Color.accentColor,
                        style: StrokeStyle(lineWidth: 2.2, lineCap: .round)
                    )
                    .rotationEffect(.degrees(-90))
            }
            .frame(width: 16, height: 16)
        }
    }

    private var statusLabelText: String {
        if state.wildlifeScanCompletedCount == 0 {
            return "Starting ANE…"
        }
        let counts = "\(state.wildlifeScanCompletedCount)/\(state.wildlifeScanTotalCount)"
        if let eta = state.formattedWildlifeScanETA {
            return "\(counts) · \(eta)"
        }
        return counts
    }

    private var wildlifeProgressPopoverContent: some View {
        let sightings = state.wildlifeScanSightingsFoundCount
        let sightingNoun = sightings == 1 ? "sighting" : "sightings"

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Wildlife Identification", systemImage: "sparkles")
                    .font(.headline)
                Spacer()
                Text("\(Int((state.wildlifeScanProgressFraction * 100).rounded()))%")
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.secondary)
            }

            ProgressView(value: state.wildlifeScanProgressFraction)
                .progressViewStyle(.linear)

            VStack(alignment: .leading, spacing: 4) {
                Text("\(state.wildlifeScanCompletedCount) of \(state.wildlifeScanTotalCount) groups analyzed · \(sightings) \(sightingNoun) found")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.primary)

                Text("Estimated time remaining: \(state.formattedWildlifeScanETA ?? "Calculating…")")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Divider()

            HStack {
                Spacer()
                Button("Stop") {
                    state.cancelWildlifeScan()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 310)
    }
}

// MARK: - Native AppKit NSSearchField Bridge (`⌘F`, Zero `@State` Macros)

private struct ToolbarSearchField: NSViewRepresentable {
    @Binding var text: String
    @Binding var isFocused: Bool
    var focusTrigger: UInt64
    var placeholder: String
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
        .all, .favorites, .picked, .bursts, .focusStacks, .panoramas, .rejected
    ]

    @Bindable var state: KestrelAppState

    private func shouldShowSidebarMediaGroupRow(_ filter: GroupFilter, count: Int) -> Bool {
        if state.groupFilter == filter {
            return true
        }
        switch filter {
        case .all, .picked, .bursts, .focusStacks, .panoramas:
            return true
        case .favorites, .rejected, .singles:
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
                        Button("Connect Photos…") {
                            Task { await state.connectPhotosLibrary() }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        if state.photosAccess == .denied {
                            Button("Privacy…") {
                                state.openSystemPhotosPrivacySettings()
                            }
                            .buttonStyle(.plain)
                            .font(.caption)
                            .foregroundStyle(.secondary)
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

            if !state.recentFolders.isEmpty {
                Section("Recent Folders", isExpanded: $state.isFoldersSectionExpanded) {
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
            }

            if !state.groups.isEmpty {
                Section("Media Groups") {
                    let rejectedPhotosCount = state.rejectedAssetCount
                    ForEach(Self.sidebarSmartFilters) { filter in
                        let count = state.groupCount(for: filter)
                        if shouldShowSidebarMediaGroupRow(filter, count: count) {
                            let isSelected = state.groupFilter == filter
                            HStack(spacing: 6) {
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

                                if filter == .rejected && rejectedPhotosCount > 0 {
                                    Button {
                                        state.deleteAllRejectedAssets(confirmLocalTrash: state.confirmLocalTrashWithDialog)
                                    } label: {
                                        Image(systemName: "trash")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                    .help("Delete \(rejectedPhotosCount) Rejected… (⇧⌫)")
                                    .accessibilityLabel("Delete \(rejectedPhotosCount) Rejected")
                                }
                            }
                            .listRowBackground(isSelected ? Color.accentColor.opacity(0.16) : Color.clear)
                            .contextMenu {
                                if filter == .rejected && rejectedPhotosCount > 0 {
                                    Button(role: .destructive) {
                                        state.deleteAllRejectedAssets(confirmLocalTrash: state.confirmLocalTrashWithDialog)
                                    } label: {
                                        Label("Delete \(rejectedPhotosCount) Rejected…", systemImage: "trash")
                                    }
                                }
                            }
                        }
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
                } else if !state.assets.isEmpty {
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

                        if state.isSubjectHighlightActive && !state.isCompareModeActive {
                            WildlifeSubjectHighlightOverlay(state: state)
                        }
                    }
                } else if state.isLoadingSource {
                    ProgressView()
                        .controlSize(.regular)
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

                if !state.photosAccess.canRead {
                    Button("Connect Apple Photos") {
                        Task { await state.connectPhotosLibrary() }
                    }
                    .buttonStyle(.bordered)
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
        return "\(asset.filename), \(format), flag: \(asset.pickState.rawValue)"
    }
}

// MARK: - Zoom/Pan-Synchronized Wildlife Subject Bounding Box & Species Callout Overlay

/// Renders a refined, zoom/pan-synchronized rounded bounding frame and `.ultraThinMaterial` species
/// callout pill over the Loupe canvas when the user clicks the species card in the Info Inspector.
///
/// Aligned with Apple's Human Interface Guidelines (https://developer.apple.com/design/human-interface-guidelines).
private struct WildlifeSubjectHighlightOverlay: View {
    @Bindable var state: KestrelAppState

    var body: some View {
        GeometryReader { geo in
            if let asset = state.selectedAsset {
                let prediction = state.speciesPredictions[asset.id]
                let isWildlife = (prediction?.primary.isWildlife != false)
                    || !(asset.speciesLabel ?? "").isEmpty
                if isWildlife,
                   let commonName = prediction?.primary.commonName ?? asset.speciesLabel ?? asset.speciesFamily,
                   !commonName.isEmpty {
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

                    if let box = state.resolvedSubjectBoundingBox(for: asset) {
                        let fitScale = state.currentAspectFitScale()
                        let zoom = state.zoomScale
                        let pan = state.panOffset

                        let projectToView: (Double, Double) -> CGPoint = { u, v in
                            let quadX = Float(2.0 * u - 1.0)
                            let quadY = Float(1.0 - 2.0 * v)
                            let ndcX = quadX * fitScale.x * zoom + pan.x
                            let ndcY = quadY * fitScale.y * zoom + pan.y
                            return CGPoint(
                                x: CGFloat(0.5 * (ndcX + 1.0)) * geo.size.width,
                                y: CGFloat(0.5 * (1.0 - ndcY)) * geo.size.height
                            )
                        }

                        let topLeft = projectToView(box.x, box.y)
                        let bottomRight = projectToView(box.x + box.width, box.y + box.height)
                        let rect = CGRect(
                            x: min(topLeft.x, bottomRight.x),
                            y: min(topLeft.y, bottomRight.y),
                            width: max(24, abs(bottomRight.x - topLeft.x)),
                            height: max(24, abs(bottomRight.y - topLeft.y))
                        )

                        let horizontalMargin = min(130.0, max(16.0, geo.size.width * 0.25))
                        let clampedMidX = min(
                            max(horizontalMargin, rect.midX),
                            max(horizontalMargin, geo.size.width - horizontalMargin)
                        )
                        let pillHalfHeight: CGFloat = 14.0
                        let preferredY: CGFloat = rect.minY < 46.0
                            ? (rect.maxY + 14.0 + pillHalfHeight)
                            : (rect.minY - 14.0 - pillHalfHeight)
                        let clampedY = min(
                            max(22.0, preferredY),
                            max(22.0, geo.size.height - 22.0)
                        )

                        ZStack {
                            ZStack {
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .stroke(Color.black.opacity(0.50), lineWidth: 3.2)
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .stroke(Color.cyan.opacity(0.92), lineWidth: 1.75)
                            }
                            .frame(width: rect.width, height: rect.height)
                            .position(x: rect.midX, y: rect.midY)
                            .allowsHitTesting(false)

                            HStack(spacing: 6) {
                                Image(systemName: "viewfinder")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.cyan)

                                Text(commonName)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)

                                if let secondaryLabel {
                                    Text(secondaryLabel)
                                        .font(.caption2)
                                        .italic()
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }

                                if let confidencePercent {
                                    Text("\(confidencePercent)%")
                                        .font(.caption2.monospacedDigit().weight(.medium))
                                        .foregroundStyle(.secondary)
                                }

                                Button {
                                    state.isSubjectHighlightActive = false
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .help("Dismiss subject highlight (Esc)")
                                .accessibilityLabel("Dismiss subject highlight")
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(.ultraThinMaterial, in: Capsule())
                            .overlay(
                                Capsule()
                                    .strokeBorder(Color.cyan.opacity(0.45), lineWidth: 0.75)
                            )
                            .shadow(color: .black.opacity(0.28), radius: 6, y: 2)
                            .position(x: clampedMidX, y: clampedY)
                        }
                        .frame(width: geo.size.width, height: geo.size.height)
                        .accessibilityElement(children: .contain)
                        .accessibilityLabel("Subject highlight: \(commonName)")
                    } else if state.isDetectingSubjectBox {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.mini)
                            Text("Locating \(commonName)…")
                                .font(.caption.weight(.medium))
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.ultraThinMaterial, in: Capsule())
                        .position(x: geo.size.width * 0.5, y: 28)
                        .accessibilityElement(children: .contain)
                        .accessibilityLabel("Subject highlight: \(commonName)")
                    }
                }
            }
        }
        .clipped()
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

            WildlifeModelSettingsSection(state: state)
        }
        .formStyle(.grouped)
        .frame(width: 520, height: 480)
        .padding(8)
    }
}
