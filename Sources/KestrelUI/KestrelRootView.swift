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
            sidebar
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
                ToolbarItem(placement: .principal) {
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

            ToolbarItemGroup(placement: .primaryAction) {
                if state.workspaceMode == .loupe, let selected = state.selectedAsset {
                    Button {
                        state.toggleFavorite()
                    } label: {
                        Label(
                            selected.isFavorite ? "Unfavorite" : "Favorite",
                            systemImage: selected.isFavorite ? "heart.fill" : "heart"
                        )
                        .foregroundStyle(selected.isFavorite ? Color.pink : Color.primary)
                    }
                    .help(selected.isFavorite ? "Unfavorite Photo (.)" : "Favorite Photo (.)")

                    Toggle(isOn: $state.showFocusPeaking) {
                        Label("Focus Peaking", systemImage: "camera.metering.spot")
                    }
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
                    .help("Toggle Fit / Actual Size 1:1 (Space or Z)")
                }

                if !state.assets.isEmpty {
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
            loupeColumn
        } else {
            switch state.workspaceMode {
            case .gallery:
                GroupGalleryGridView(state: state)
            case .loupe:
                loupeColumn
            case .insights:
                ShootInsightsView(state: state)
            }
        }
    }

    // MARK: - Scannable Apple Photos–Style Collapsible Sidebar

    private static let sidebarSmartFilters: [GroupFilter] = [
        .all, .favorites, .picked, .bursts, .focusStacks, .panoramas, .rejected
    ]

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

    private var sidebar: some View {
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
                                        state.deleteAllRejectedAssets()
                                    } label: {
                                        Image(systemName: "trash")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                    .help("Delete \(rejectedPhotosCount) Rejected… (⇧⌘⌫)")
                                    .accessibilityLabel("Delete \(rejectedPhotosCount) Rejected")
                                }
                            }
                            .listRowBackground(isSelected ? Color.accentColor.opacity(0.16) : Color.clear)
                            .contextMenu {
                                if filter == .rejected && rejectedPhotosCount > 0 {
                                    Button(role: .destructive) {
                                        state.deleteAllRejectedAssets()
                                    } label: {
                                        Label("Delete \(rejectedPhotosCount) Rejected…", systemImage: "trash")
                                    }
                                }
                            }
                        }
                    }
                }

                Section("Wildlife") {
                    let familyList = state.discoveredFamilyLabels
                    let speciesList = state.discoveredSpeciesLabels
                    let unscannedCount = state.unscannedWildlifeGroupCount

                    // Full-row clickable scan control inside the Section body (never inside Section header,
                    // where macOS NSOutlineView sidebar group headers swallow mouse clicks).
                    if state.isScanningWildlife {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                            Text(
                                state.wildlifeScanCompletedCount == 0
                                    ? "Preparing Neural Engine…"
                                    : "Scanning \(state.wildlifeScanCompletedCount) / \(state.wildlifeScanTotalCount)"
                            )
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            Spacer(minLength: 4)
                            Button("Stop") {
                                state.cancelWildlifeScan()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                            .accessibilityLabel("Stop wildlife scan")
                        }
                        .padding(.vertical, 2)
                    } else if unscannedCount > 0 {
                        Button {
                            state.scanUnscannedWildlife(automaticBackground: false)
                        } label: {
                            HStack(spacing: 7) {
                                Image(systemName: "sparkles")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(Color.accentColor)
                                Text("Scan Wildlife")
                                    .fontWeight(.medium)
                                Spacer()
                                Text("\(unscannedCount)")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Identify wildlife species and families across \(unscannedCount) unscanned groups (⌥⇧⌘I)")
                        .accessibilityLabel("Scan wildlife in view")
                    } else {
                        Button {
                            state.rescanAllWildlife()
                        } label: {
                            HStack(spacing: 7) {
                                Image(systemName: "arrow.clockwise")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                Text(familyList.isEmpty && speciesList.isEmpty ? "Scan Wildlife Again" : "Re-scan Wildlife")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Spacer()
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Re-run wildlife species and family identification on groups in view")
                        .accessibilityLabel("Re-scan wildlife in view")
                    }

                    ForEach(familyList, id: \.self) { family in
                        let isSelected = state.speciesFamilyFilterLabel == family
                        Button {
                            state.speciesFamilyFilterLabel = isSelected ? nil : family
                        } label: {
                            HStack(spacing: 6) {
                                Label(family, systemImage: "pawprint")
                                    .fontWeight(isSelected ? .semibold : .regular)
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                                Text("Family")
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(.quaternary.opacity(0.6), in: Capsule())
                                if isSelected {
                                    Image(systemName: "checkmark")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(isSelected ? Color.accentColor.opacity(0.16) : Color.clear)
                    }

                    ForEach(speciesList, id: \.self) { species in
                        let isSelected = state.speciesFilterLabel == species
                        Button {
                            state.speciesFilterLabel = isSelected ? nil : species
                        } label: {
                            HStack {
                                Label(species, systemImage: "bird")
                                    .fontWeight(isSelected ? .semibold : .regular)
                                    .lineLimit(1)
                                Spacer()
                                if isSelected {
                                    Image(systemName: "checkmark")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(isSelected ? Color.accentColor.opacity(0.16) : Color.clear)
                    }
                }
            }
        }
        .listStyle(.sidebar)
    }

    // MARK: - Loupe Canvas, Contextual Workflow HUDs & Floating Pill

    private var loupeColumn: some View {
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
                        } else if state.isScanningWildlife {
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
                            .padding(.vertical, 6)
                            .background(.ultraThinMaterial, in: Capsule())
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
