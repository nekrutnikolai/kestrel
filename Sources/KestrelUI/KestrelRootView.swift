import KestrelCompute
import KestrelCore
import KestrelPhotos
import SwiftUI
import UniformTypeIdentifiers

/// Primary 3-column macOS workspace built on `NavigationSplitView`.
///
/// Implements the calm, keyboard-first triage ergonomics specified in Kestrel's
/// UX design and Apple's Human Interface Guidelines for macOS
/// (https://developer.apple.com/design/human-interface-guidelines):
/// translucent sidebar, Display P3 neutral-gray Metal canvas + filmstrip,
/// and grouped native EXIF/triage inspector.
public struct KestrelRootView: View {
    @Bindable var state: KestrelAppState

    public init(state: KestrelAppState) {
        self.state = state
    }

    public var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 220, ideal: 250, max: 320)
        } detail: {
            HSplitView {
                canvasColumn
                if state.showInspector {
                    InspectorView(state: state)
                }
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

            ToolbarItemGroup(placement: .primaryAction) {
                Toggle(isOn: $state.showFocusPeaking) {
                    Label("Focus Peaking", systemImage: "camera.metering.spot")
                }
                .help("Toggle real-time Metal focus peaking (F)")

                Button {
                    state.toggleZoom100()
                } label: {
                    Label("Zoom", systemImage: state.zoomScale > 1.05 ? "minus.magnifyingglass" : "plus.magnifyingglass")
                }
                .help("Toggle Fit / Zoom (Z)")

                Button {
                    state.showInspector.toggle()
                } label: {
                    Label("Inspector", systemImage: "sidebar.right")
                }
                .help("Toggle EXIF & Triage Inspector")
            }
        }
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            handleDrop(providers)
        }
        .navigationTitle("Kestrel")
        .navigationSubtitle(state.statusMessage)
    }

    private var sidebar: some View {
        List {
            Section("Apple Photos Library") {
                if state.photosAccess.canRead {
                    ForEach(state.photosAlbums) { album in
                        Button {
                            Task { await state.openPhotosAlbum(album) }
                        } label: {
                            HStack {
                                Label(album.title, systemImage: album.systemImage)
                                Spacer()
                                Text("\(album.estimatedCount)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Connect your Apple Photos library via PhotoKit to browse RAW albums non-destructively.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button("Connect Apple Photos") {
                            Task { await state.connectPhotosLibrary() }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                    .padding(.vertical, 4)
                }
            }

            Section("Local Folders") {
                Button {
                    state.promptOpenFolder()
                } label: {
                    Label("Open Shoot Folder…", systemImage: "folder")
                }
                .buttonStyle(.plain)

                ForEach(state.recentFolders, id: \.self) { folder in
                    Button {
                        Task { await state.openFolder(folder) }
                    } label: {
                        Label(folder.lastPathComponent, systemImage: "externaldrive")
                    }
                    .buttonStyle(.plain)
                }
            }

            if !state.groups.isEmpty {
                Section("Groups") {
                    Picker("Filter", selection: $state.groupFilter) {
                        ForEach(GroupFilter.allCases) { filter in
                            Text(filter.rawValue).tag(filter)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)

                    ForEach(state.filteredGroups) { group in
                        Button {
                            state.selectGroup(group)
                        } label: {
                            HStack {
                                Label(
                                    group.customTitle ?? "\(group.kind.displayName)",
                                    systemImage: group.kind.systemImage
                                )
                                Spacer()
                                Text("\(group.count)")
                                    .font(.caption.monospacedDigit())
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1)
                                    .background(.quaternary, in: Capsule())
                            }
                            .padding(.vertical, 2)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(
                            state.selectedGroupID == group.id
                                ? Color.accentColor.opacity(0.18)
                                : Color.clear
                        )
                    }
                }
            }
        }
        .listStyle(.sidebar)
    }

    private var canvasColumn: some View {
        VStack(spacing: 0) {
            ZStack {
                Color(red: 0.118, green: 0.118, blue: 0.125)

                if let metalContext = state.metalContext, state.activeTexture != nil {
                    MetalImageViewport(
                        metalContext: metalContext,
                        texture: state.activeTexture,
                        zoomScale: $state.zoomScale,
                        panOffset: $state.panOffset,
                        exposureEV: state.exposureEV,
                        focusPeaking: state.showFocusPeaking,
                        onDoubleClick: { state.toggleZoom100() }
                    )
                } else if let fallback = state.activeFallbackImage {
                    Image(decorative: fallback, scale: 1.0)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .padding(16)
                } else if state.isLoadingSource {
                    ProgressView("Scanning photos…")
                        .foregroundStyle(.white)
                } else {
                    ContentUnavailableView {
                        Label("Welcome to Kestrel", systemImage: "camera.aperture")
                            .foregroundStyle(.white)
                    } description: {
                        Text("Connect your Apple Photos library in the sidebar or drop a RAW folder here.")
                            .foregroundStyle(.secondary)
                    } actions: {
                        HStack(spacing: 12) {
                            if !state.photosAccess.canRead {
                                Button("Connect Apple Photos") {
                                    Task { await state.connectPhotosLibrary() }
                                }
                                .buttonStyle(.borderedProminent)
                            }
                            Button("Open Folder…") {
                                state.promptOpenFolder()
                            }
                        }
                    }
                }

                if state.isDecodingFullImage {
                    VStack {
                        HStack {
                            Spacer()
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.small)
                                Text("GPU RAW Decode")
                                    .font(.caption)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(.ultraThinMaterial, in: Capsule())
                            .padding(12)
                        }
                        Spacer()
                    }
                }

                if let error = state.errorMessage {
                    VStack {
                        Spacer()
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(.red.opacity(0.82), in: Capsule())
                            .padding(14)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if !state.displayedFilmstripAssets.isEmpty {
                Divider()
                FilmstripView(state: state)
            }
        }
        .frame(minWidth: 520, minHeight: 420)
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
                    await state.openFolder(folder)
                }
            }
        }
        return true
    }
}
