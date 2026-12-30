import AppKit
import CoreGraphics
import Foundation
import KestrelCore
import SwiftUI
import os
import simd

/// Represents the active photo source selected in the Kestrel sidebar.
public enum SidebarSource: Hashable, Sendable {
    /// An album inside the user's Apple Photos Library.
    case photosAlbum(LibraryAlbum)
    /// A local directory or SD card folder on disk.
    case localFolder(URL)

    /// User-facing title shown in the macOS window titlebar.
    public var displayTitle: String {
        switch self {
        case let .photosAlbum(album): return album.title
        case let .localFolder(url): return url.lastPathComponent
        }
    }
}

/// Smart filter options for narrowing displayed groups from the toolbar filter menu.
public enum GroupFilter: String, CaseIterable, Identifiable, Sendable {
    case all = "All Groups"
    case bursts = "Bursts"
    case focusStacks = "Focus Stacks"
    case panoramas = "Panoramas"
    case singles = "Singles"
    case picked = "Picked"

    public var id: String { rawValue }

    /// SF Symbol representing this smart group filter.
    public var systemImage: String {
        switch self {
        case .all: return "square.grid.2x2"
        case .bursts: return "square.stack.3d.down.right"
        case .focusStacks: return "camera.metering.multispot"
        case .panoramas: return "pano"
        case .singles: return "photo"
        case .picked: return "checkmark.circle"
        }
    }
}

/// Root `@MainActor` observable coordinator driving Kestrel's decoupled frontend.
///
/// Consumes only pure-Swift protocols and value types from `KestrelCore` (`KestrelServices` +
/// `ViewportSurfaceProvider`) so the entire UI can be modified, previewed, or tested against
/// `MockKestrelServices` without importing `KestrelCompute`, `KestrelML`, or `KestrelPhotos`.
@MainActor
@Observable
public final class KestrelAppState {
    private static let logger = Logger(subsystem: "com.nekrutnikolai.kestrel", category: "AppState")

    // MARK: - Workspace Mode & Source State

    public var workspaceMode: WorkspaceMode = .loupe
    public var isBootstrapped: Bool = false
    public var isRefreshingAlbums: Bool = false
    public var photosAccess: LibraryAccessState = .notDetermined
    public var photosAlbums: [LibraryAlbum] = []
    public var recentFolders: [URL] = []
    public var activeSource: SidebarSource?
    public var isPhotosSectionExpanded: Bool = true
    public var isFoldersSectionExpanded: Bool = true
    public var isDropTargeted: Bool = false

    // MARK: - Asset, Group & Insights Filter State

    public var assets: [PhotoAsset] = []
    public var groups: [PhotoGroup] = []
    public var groupFilter: GroupFilter = .all
    public var insightsDrilldownFilter: InsightsDrilldownFilter?
    public var speciesFilterLabel: String?
    public var selectedGroupID: String?
    public var selectedAssetID: String?

    // MARK: - Workflow & Compute Results State (Used by Wave 1 UI Agents)

    public var isCompareModeActive: Bool = false
    public var compareCandidateAssetID: String?
    public var focusStackResults: [String: FocusStackResult] = [:]
    public var excludedFocusSliceIDs: [String: Set<String>] = [:]
    public var panoramaResults: [String: PanoramaResult] = [:]
    public var speciesPredictions: [String: SpeciesPrediction] = [:]
    public var modelPackStatus: ModelPackStatus = .notInstalled

    // MARK: - Progressive Image & Opaque Frame State

    public var thumbnails: [String: CGImage] = [:]
    public var activeFrame: RenderedFrame?
    public var activeFrameAssetID: String?
    public var activeFallbackImage: CGImage?

    // MARK: - Calm Progress, HUD & Diagnostics State

    public var isLoadingSource: Bool = false
    public var isDecodingFullImage: Bool = false
    public var isRankingBursts: Bool = false
    public var activeOperationLabel: String?
    public var activeOperationProgress: Double?
    public var downloadProgress: Double?
    public var transientHUDMessage: String?
    public var errorMessage: String?

    // MARK: - Viewport & Inspector State (Canvas-First: Inspector Hidden on Cold Launch)

    public var showInspector: Bool = false
    public var showExportPopover: Bool = false {
        didSet {
            if showExportPopover {
                isAnyModalPopoverOpen = true
            } else {
                isAnyModalPopoverOpen = InspectorSpeciesController.shared(for: self).isSpeciesPopoverPresented
            }
        }
    }
    public var isAnyModalPopoverOpen: Bool = false
    public var galleryTileSize: Double = 210
    public var gallerySquareAspect: Bool = false
    public var zoomScale: Float = 1.0
    public var panOffset: SIMD2<Float> = .zero
    public var exposureEV: Float = 0.0
    public var showFocusPeaking: Bool = false
    public var viewportDrawableSize: CGSize = CGSize(width: 1600, height: 1200)

    // MARK: - Settings State (Persisted via UserDefaults)

    private enum PreferenceKey {
        static let preferredExportFormat = "kestrel.settings.preferredExportFormat"
        static let burstMaxGapSeconds = "kestrel.settings.burstMaxGapSeconds"
        static let enableOnlineSpeciesVerification = "kestrel.settings.enableOnlineSpeciesVerification"
        static let preferredOnlineVerifier = "kestrel.settings.preferredOnlineVerifier"
        static let includeCoarseLocationOnline = "kestrel.settings.includeCoarseLocationOnline"
    }

    public var preferredExportFormat: ExportMasterFormat = .heif10Bit {
        didSet {
            UserDefaults.standard.set(preferredExportFormat.rawValue, forKey: PreferenceKey.preferredExportFormat)
        }
    }
    public var burstMaxGapSeconds: Double = 2.0 {
        didSet {
            UserDefaults.standard.set(burstMaxGapSeconds, forKey: PreferenceKey.burstMaxGapSeconds)
        }
    }
    public var enableOnlineSpeciesVerification: Bool = false {
        didSet {
            UserDefaults.standard.set(enableOnlineSpeciesVerification, forKey: PreferenceKey.enableOnlineSpeciesVerification)
        }
    }
    public var preferredOnlineVerifier: OnlineVerifierKind = .visionLLM {
        didSet {
            UserDefaults.standard.set(preferredOnlineVerifier.rawValue, forKey: PreferenceKey.preferredOnlineVerifier)
        }
    }
    public var includeCoarseLocationOnline: Bool = true {
        didSet {
            UserDefaults.standard.set(includeCoarseLocationOnline, forKey: PreferenceKey.includeCoarseLocationOnline)
        }
    }

    // MARK: - Injected Decoupled Services

    public var services: KestrelServices
    public var viewportProvider: any ViewportSurfaceProvider
    public let undoManager = UndoManager()
    private var catalog: SidecarCatalog?
    private let bootstrapFactory: (@Sendable () async -> (services: KestrelServices, viewport: any ViewportSurfaceProvider))?

    // MARK: - Concurrency, Key Monitor & Bounded LRU Tracking

    private var sourceGeneration: UInt64 = 0
    private var sourceLoadTask: Task<Void, Never>?
    private var groupRefinementTask: Task<Void, Never>?
    private var decodeTask: Task<Void, Never>?
    private var burstScoringTask: Task<Void, Never>?
    private var hudDismissTask: Task<Void, Never>?
    private var keyMonitor: Any?
    private var thumbnailTasks: [String: Task<Void, Never>] = [:]
    private var thumbnailLRUOrder: [String] = []
    private let maxCachedThumbnails = 320
    private let maxConcurrentThumbnailLoads = 6
    private var pendingThumbnailQueue: [PhotoAsset] = []

    /// Creates an empty `KestrelAppState` with zero synchronous I/O or shader compilation.
    ///
    /// Args:
    ///   services: Initial service container (defaults to `MockKestrelServices.make()`).
    ///   viewportProvider: Viewport surface builder (defaults to `FallbackViewportSurfaceProvider()`).
    ///   bootstrapFactory: Optional async live-service builder invoked inside `bootstrap()` off `@MainActor`.
    public init(
        services: KestrelServices = MockKestrelServices.make(),
        viewportProvider: any ViewportSurfaceProvider = FallbackViewportSurfaceProvider(),
        bootstrapFactory: (@Sendable () async -> (services: KestrelServices, viewport: any ViewportSurfaceProvider))? = nil
    ) {
        self.services = services
        self.viewportProvider = viewportProvider
        self.bootstrapFactory = bootstrapFactory

        let defaults = UserDefaults.standard
        if let rawFormat = defaults.string(forKey: PreferenceKey.preferredExportFormat),
           let parsedFormat = ExportMasterFormat(rawValue: rawFormat) {
            self.preferredExportFormat = parsedFormat
        }
        if defaults.object(forKey: PreferenceKey.burstMaxGapSeconds) != nil {
            let savedGap = defaults.double(forKey: PreferenceKey.burstMaxGapSeconds)
            if savedGap >= 0.5 && savedGap <= 6.0 {
                self.burstMaxGapSeconds = savedGap
            }
        }
        if defaults.object(forKey: PreferenceKey.enableOnlineSpeciesVerification) != nil {
            self.enableOnlineSpeciesVerification = defaults.bool(forKey: PreferenceKey.enableOnlineSpeciesVerification)
        }
        if let rawVerifier = defaults.string(forKey: PreferenceKey.preferredOnlineVerifier),
           let parsedVerifier = OnlineVerifierKind(rawValue: rawVerifier) {
            self.preferredOnlineVerifier = parsedVerifier
        }
        if defaults.object(forKey: PreferenceKey.includeCoarseLocationOnline) != nil {
            self.includeCoarseLocationOnline = defaults.bool(forKey: PreferenceKey.includeCoarseLocationOnline)
        }
    }

    /// Asynchronously initializes live services, the WAL SQLite catalog, key monitor, and initial Photos albums.
    public func bootstrap() async {
        guard !isBootstrapped else { return }
        isBootstrapped = true
        installWindowKeyMonitorIfNeeded()

        if let bootstrapFactory {
            let live = await bootstrapFactory()
            self.services = live.services
            self.viewportProvider = live.viewport
            WildlifePreferencesStore.shared(for: self).hydrateAPIKey(for: preferredOnlineVerifier, state: self)
        }

        do {
            self.catalog = try await services.catalogProvider()
        } catch {
            Self.logger.error("SidecarCatalog failed to open: \(error.localizedDescription)")
            self.errorMessage = "Catalog unavailable (picks won't persist across restarts): \(error.localizedDescription)"
        }

        self.modelPackStatus = await services.speciesID.modelPackStatus()
        self.photosAccess = services.photoSource.currentAccessState()
        if photosAccess.canRead {
            await refreshPhotosAlbums()
            if activeSource == nil,
               let preferred = photosAlbums.first(where: { $0.title == "RAW" }) ?? photosAlbums.first {
                openPhotosAlbum(preferred)
            }
        }
    }

    // MARK: - Window-Level Non-Text Keyboard Triage Monitor

    private func installWindowKeyMonitorIfNeeded() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.handleKeyDownEvent(event) ? nil : event
        }
    }

    private func handleKeyDownEvent(_ event: NSEvent) -> Bool {
        let disallowed: NSEvent.ModifierFlags = [.command, .control, .option]
        guard event.modifierFlags.intersection(disallowed).isEmpty else { return false }

        if showExportPopover
            || isAnyModalPopoverOpen
            || InspectorSpeciesController.shared(for: self).isSpeciesPopoverPresented {
            return false
        }

        if let window = event.window {
            if window.attachedSheet != nil { return false }
            if window.parent != nil { return false }
            if window.level != .normal { return false }
            if window.className.contains("Popover") { return false }
            if window.title == "Settings"
                || window.identifier?.rawValue.contains("Settings") == true {
                return false
            }
            if let responder = window.firstResponder,
               responder is NSText || responder is NSTextView {
                return false
            }
        }

        guard !assets.isEmpty else { return false }

        if workspaceMode == .insights {
            guard let chars = event.charactersIgnoringModifiers?.lowercased(), let ch = chars.first else {
                return false
            }
            switch ch {
            case "g":
                workspaceMode = .gallery
                return true
            case "i":
                showInspector.toggle()
                return true
            default:
                return false
            }
        }

        switch event.keyCode {
        case 123: // Left Arrow
            if workspaceMode == .gallery {
                selectAdjacentGroup(offset: -1)
            } else {
                selectAdjacentAsset(offset: -1)
            }
            return true
        case 124: // Right Arrow
            if workspaceMode == .gallery {
                selectAdjacentGroup(offset: 1)
            } else {
                selectAdjacentAsset(offset: 1)
            }
            return true
        case 126: // Up Arrow
            selectAdjacentGroup(offset: -1)
            return true
        case 125: // Down Arrow
            selectAdjacentGroup(offset: 1)
            return true
        case 36:  // Return -> Dive into Loupe from Gallery or commit group
            if workspaceMode == .gallery {
                workspaceMode = .loupe
                return true
            }
            return false
        case 53:  // Escape -> Exit Compare or return from Loupe to Gallery
            if isCompareModeActive {
                isCompareModeActive = false
                return true
            }
            if workspaceMode == .loupe {
                workspaceMode = .gallery
                return true
            }
            return false
        case 49:  // Space -> Fit <-> 1:1 Loupe
            if workspaceMode == .gallery {
                workspaceMode = .loupe
            } else {
                toggleZoom100()
            }
            return true
        default:
            break
        }

        guard let chars = event.charactersIgnoringModifiers?.lowercased(), let ch = chars.first else {
            return false
        }
        switch ch {
        case "g":
            workspaceMode = (workspaceMode == .gallery) ? .loupe : .gallery
            return true
        case "p":
            setPickState(.picked, advance: true)
            return true
        case "x":
            setPickState(.rejected, advance: true)
            return true
        case "u":
            setPickState(.undecided)
            return true
        case "f":
            showFocusPeaking.toggle()
            showTransientHUD(showFocusPeaking ? "Focus Peaking On" : "Focus Peaking Off")
            return true
        case "z":
            toggleZoom100()
            return true
        case "i":
            showInspector.toggle()
            return true
        case "c":
            if (selectedGroup?.count ?? 0) > 1 {
                isCompareModeActive.toggle()
                if isCompareModeActive {
                    workspaceMode = .loupe
                }
                return true
            }
            return false
        default:
            return false
        }
    }

    // MARK: - Derived Window Chrome, Insights & Collections

    /// Active window title (`"Kestrel"` when no source is open).
    public var windowTitle: String {
        activeSource?.displayTitle ?? "Kestrel"
    }

    /// Calm human-readable window subtitle (`"18 Picked · 412 Photos · 68 Groups"`).
    public var windowSubtitle: String {
        if isLoadingSource { return "Scanning photos…" }
        guard !assets.isEmpty else { return "" }
        let pickedCount = assets.reduce(into: 0) { count, item in
            if item.pickState == .picked { count += 1 }
        }
        var parts: [String] = []
        if pickedCount > 0 { parts.append("\(pickedCount) Picked") }
        parts.append("\(assets.count) \(assets.count == 1 ? "Photo" : "Photos")")
        if groups.count > 1 { parts.append("\(groups.count) Groups") }
        return parts.joined(separator: " · ")
    }

    /// Whether the active shoot mixes RAW and non-RAW images.
    public var hasMixedFormats: Bool {
        var sawRAW = false
        var sawStandard = false
        for item in assets {
            if item.metadata.isRAW { sawRAW = true } else { sawStandard = true }
            if sawRAW && sawStandard { return true }
        }
        return false
    }

    /// Sorted unique wildlife species names discovered across the active shoot (powers sidebar `By Species` filter).
    public var discoveredSpeciesLabels: [String] {
        var names = Set<String>()
        for asset in assets {
            if let pred = speciesPredictions[asset.id] {
                names.insert(pred.primary.commonName)
            } else if let label = asset.speciesLabel, !label.isEmpty {
                names.insert(label)
            }
        }
        return names.sorted()
    }

    /// Groups matching the active toolbar `groupFilter` and sidebar `speciesFilterLabel`.
    private func groupsMatchingToolbarAndSpeciesFilters() -> [PhotoGroup] {
        var base: [PhotoGroup]
        switch groupFilter {
        case .all:
            base = groups
        case .bursts:
            base = groups.filter { $0.kind == .burst }
        case .focusStacks:
            base = groups.filter { $0.kind == .focusBracket }
        case .panoramas:
            base = groups.filter { $0.kind == .panorama }
        case .singles:
            base = groups.filter { $0.kind == .single }
        case .picked:
            let pickedSet = Set(assets.filter { $0.pickState == .picked }.map(\.id))
            base = groups.filter { $0.assetIDs.contains(where: { pickedSet.contains($0) }) }
        }

        if let species = speciesFilterLabel {
            let matchingAssets = Set(assets.filter {
                $0.speciesLabel == species || speciesPredictions[$0.id]?.primary.commonName == species
            }.map(\.id))
            base = base.filter { $0.assetIDs.contains(where: { matchingAssets.contains($0) }) }
        }
        return base
    }

    /// Groups matching the active toolbar `groupFilter`, `speciesFilterLabel`, and `insightsDrilldownFilter`.
    public var filteredGroups: [PhotoGroup] {
        var base = groupsMatchingToolbarAndSpeciesFilters()
        if let drill = insightsDrilldownFilter {
            base = base.filter { drill.matchingGroupIDs.contains($0.id) }
        }
        return base
    }

    /// Aggregated `ShootInsightsSnapshot` computed dynamically over currently filtered groups.
    public var currentInsightsSnapshot: ShootInsightsSnapshot {
        let lookup = Dictionary(uniqueKeysWithValues: assets.map { ($0.id, $0) })
        let targetGroups = groupsMatchingToolbarAndSpeciesFilters()
        return ShootInsightsAggregator.aggregate(
            groups: targetGroups,
            assetsByID: lookup,
            predictionsByAssetID: speciesPredictions
        )
    }

    /// Applies an interactive filter from a clicked `Insights` map pin or chart bar and opens `Gallery`.
    public func applyInsightsDrilldown(title: String, matchingGroupIDs: Set<String>) {
        insightsDrilldownFilter = InsightsDrilldownFilter(title: title, matchingGroupIDs: matchingGroupIDs)
        workspaceMode = .gallery
        if let first = filteredGroups.first {
            selectGroup(first)
        }
    }

    /// Clears any active `Insights` drill-down chip.
    public func clearInsightsDrilldown() {
        insightsDrilldownFilter = nil
    }

    public var selectedAsset: PhotoAsset? {
        guard let id = selectedAssetID else { return nil }
        return assets.first { $0.id == id }
    }

    public var selectedGroup: PhotoGroup? {
        guard let id = selectedGroupID else { return nil }
        return groups.first { $0.id == id }
    }

    public var displayedFilmstripAssets: [PhotoAsset] {
        if let group = selectedGroup {
            let lookup = Dictionary(uniqueKeysWithValues: assets.map { ($0.id, $0) })
            return group.assetIDs.compactMap { lookup[$0] }
        }
        return assets
    }

    public func asset(forID id: String?) -> PhotoAsset? {
        guard let id else { return nil }
        return assets.first { $0.id == id }
    }

    public func showTransientHUD(_ message: String) {
        hudDismissTask?.cancel()
        transientHUDMessage = message
        hudDismissTask = Task {
            try? await Task.sleep(for: .milliseconds(850))
            if !Task.isCancelled {
                self.transientHUDMessage = nil
            }
        }
    }

    public func dismissError() {
        errorMessage = nil
    }

    public func openSystemPhotosPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Photos") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Apple Photos & Local Folder Loading

    public func connectPhotosLibrary() async {
        let state = await services.photoSource.requestAccess()
        self.photosAccess = state
        if state.canRead {
            await refreshPhotosAlbums()
            if activeSource == nil,
               let preferred = photosAlbums.first(where: { $0.title == "RAW" }) ?? photosAlbums.first {
                openPhotosAlbum(preferred)
            }
        } else {
            errorMessage = "Photos Library access denied. Enable Kestrel in System Settings → Privacy & Security → Photos."
        }
    }

    public func refreshPhotosAlbums() async {
        isRefreshingAlbums = true
        defer { isRefreshingAlbums = false }
        do {
            photosAlbums = try await services.photoSource.fetchAlbums()
        } catch is CancellationError {
            return
        } catch {
            Self.logger.error("Failed to fetch Photos albums: \(error.localizedDescription)")
            errorMessage = error.localizedDescription
        }
    }

    public func openPhotosAlbum(_ album: LibraryAlbum) {
        sourceGeneration &+= 1
        let gen = sourceGeneration
        sourceLoadTask?.cancel()
        burstScoringTask?.cancel()

        activeSource = .photosAlbum(album)
        isFoldersSectionExpanded = false
        isLoadingSource = true
        errorMessage = nil
        clearCurrentImages()

        let photoSource = services.photoSource
        sourceLoadTask = Task {
            do {
                var loaded = try await photoSource.fetchAlbumAssets(albumID: album.id, limit: 1_000)
                guard gen == self.sourceGeneration, !Task.isCancelled else { return }
                loaded = await self.mergeCatalogState(into: loaded)
                guard gen == self.sourceGeneration, !Task.isCancelled else { return }
                await self.applyLoadedAssets(loaded, generation: gen)
            } catch is CancellationError {
                return
            } catch {
                guard gen == self.sourceGeneration else { return }
                Self.logger.error("Album load failed: \(error.localizedDescription)")
                self.errorMessage = error.localizedDescription
            }
            if gen == self.sourceGeneration {
                self.isLoadingSource = false
            }
        }
    }

    public func promptOpenFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Open Shoot Folder"
        if panel.runModal() == .OK, let url = panel.url {
            openFolder(url)
        }
    }

    public func openFolder(_ url: URL) {
        if !recentFolders.contains(url) {
            recentFolders.insert(url, at: 0)
        }
        sourceGeneration &+= 1
        let gen = sourceGeneration
        sourceLoadTask?.cancel()
        burstScoringTask?.cancel()

        activeSource = .localFolder(url)
        isPhotosSectionExpanded = false
        isFoldersSectionExpanded = true
        isLoadingSource = true
        errorMessage = nil
        clearCurrentImages()

        let photoSource = services.photoSource
        sourceLoadTask = Task {
            do {
                var loaded = try await photoSource.scanFolder(url: url)
                guard gen == self.sourceGeneration, !Task.isCancelled else { return }
                loaded = await self.mergeCatalogState(into: loaded)
                guard gen == self.sourceGeneration, !Task.isCancelled else { return }
                await self.applyLoadedAssets(loaded, generation: gen)
            } catch is CancellationError {
                return
            } catch {
                guard gen == self.sourceGeneration else { return }
                Self.logger.error("Folder scan failed: \(error.localizedDescription)")
                self.errorMessage = error.localizedDescription
            }
            if gen == self.sourceGeneration {
                self.isLoadingSource = false
            }
        }
    }

    // MARK: - Selection, Continuous Cross-Group Navigation & Triage

    public func selectGroup(_ group: PhotoGroup?) {
        selectedGroupID = group?.id
        if let targetID = group?.primaryAssetID {
            selectAsset(id: targetID, forceReload: false)
        }
    }

    public func selectAdjacentGroup(offset: Int) {
        let visibleGroups = filteredGroups
        guard !visibleGroups.isEmpty else { return }
        guard let currentGroupID = selectedGroupID,
              let gIdx = visibleGroups.firstIndex(where: { $0.id == currentGroupID }) else {
            selectGroup(visibleGroups[0])
            return
        }
        let nextIdx = max(0, min(visibleGroups.count - 1, gIdx + offset))
        if nextIdx != gIdx {
            selectGroup(visibleGroups[nextIdx])
        }
    }

    public func selectAsset(id: String, forceReload: Bool = false) {
        guard forceReload || selectedAssetID != id else { return }
        selectedAssetID = id
        if let owningGroup = groups.first(where: { $0.assetIDs.contains(id) }),
           selectedGroupID != owningGroup.id {
            selectedGroupID = owningGroup.id
        }
        if !isCompareModeActive {
            resetViewportTransform()
        }

        // Immediately clear any prior asset's rendered frame so Photo A never stays visible under Photo B.
        if activeFrameAssetID != id {
            activeFrame = nil
            activeFrameAssetID = nil
        }
        activeFallbackImage = thumbnails[id]
        downloadProgress = nil
        errorMessage = nil

        loadFullResolution(for: id, fullSensorResolution: isCompareModeActive && zoomScale > 1.5)
    }

    public func selectAdjacentAsset(offset: Int) {
        if isCompareModeActive,
           let groupAssetIDs = selectedGroup?.assetIDs,
           groupAssetIDs.count > 1 {
            let pinnedID = compareCandidateAssetID ?? selectedGroup?.primaryAssetID
            let challengers = groupAssetIDs.filter { $0 != pinnedID }
            guard !challengers.isEmpty else { return }

            guard let currentID = selectedAssetID,
                  let idx = challengers.firstIndex(of: currentID) else {
                selectAsset(id: challengers[0])
                return
            }
            let nextIdx = max(0, min(challengers.count - 1, idx + offset))
            if nextIdx != idx {
                selectAsset(id: challengers[nextIdx])
            }
            return
        }

        let visibleGroups = filteredGroups
        let flatAssetIDs: [String] = !visibleGroups.isEmpty
            ? visibleGroups.flatMap(\.assetIDs)
            : assets.map(\.id)
        guard !flatAssetIDs.isEmpty else { return }

        guard let currentID = selectedAssetID,
              let idx = flatAssetIDs.firstIndex(of: currentID) else {
            selectAsset(id: flatAssetIDs[0])
            return
        }
        let nextIdx = max(0, min(flatAssetIDs.count - 1, idx + offset))
        if nextIdx != idx {
            selectAsset(id: flatAssetIDs[nextIdx])
        }
    }

    public func setPickState(_ state: PickState, forAssetID targetID: String? = nil, advance: Bool = false) {
        guard let id = targetID ?? selectedAssetID,
              let idx = assets.firstIndex(where: { $0.id == id }) else { return }
        let previousState = assets[idx].pickState
        guard previousState != state else {
            if advance { selectAdjacentAsset(offset: 1) }
            return
        }

        undoManager.registerUndo(withTarget: self) { target in
            target.setPickState(previousState, forAssetID: id, advance: false)
        }

        assets[idx].pickState = state
        let asset = assets[idx]
        let activeCatalog = catalog

        switch state {
        case .picked: showTransientHUD("Picked")
        case .rejected: showTransientHUD("Rejected")
        case .undecided: showTransientHUD("Unflagged")
        }

        Task {
            guard let activeCatalog else {
                self.errorMessage = "Catalog is unavailable; triage state could not be saved to disk."
                return
            }
            do {
                try await activeCatalog.saveState(
                    assetID: asset.id,
                    pickState: state,
                    sharpnessScore: asset.sharpnessScore,
                    speciesLabel: asset.speciesLabel
                )
            } catch {
                Self.logger.error("Failed to save pick state for \(asset.id): \(error.localizedDescription)")
                self.errorMessage = "Failed to save triage flag: \(error.localizedDescription)"
            }
        }

        if advance && id == selectedAssetID {
            selectAdjacentAsset(offset: 1)
        }
    }

    // MARK: - True 1:1 Zoom Math

    public func resetViewportTransform() {
        zoomScale = 1.0
        panOffset = .zero
    }

    public func currentAspectFitScale() -> SIMD2<Float> {
        let viewW = max(Float(viewportDrawableSize.width), 1)
        let viewH = max(Float(viewportDrawableSize.height), 1)
        let viewAspect = viewW / viewH

        let imgW: Float
        let imgH: Float
        if let frame = activeFrame {
            imgW = Float(max(frame.pixelWidth, 1))
            imgH = Float(max(frame.pixelHeight, 1))
        } else if let asset = selectedAsset,
                  let mw = asset.metadata.pixelWidth,
                  let mh = asset.metadata.pixelHeight,
                  mw > 0, mh > 0 {
            imgW = Float(mw)
            imgH = Float(mh)
        } else {
            imgW = viewW
            imgH = viewH
        }

        let imgAspect = imgW / imgH
        var fit = SIMD2<Float>(1, 1)
        if imgAspect > viewAspect {
            fit.y = viewAspect / imgAspect
        } else {
            fit.x = imgAspect / viewAspect
        }
        return fit
    }

    public func true100PercentZoomScale() -> Float {
        let fit = currentAspectFitScale()
        let drawW = max(Float(viewportDrawableSize.width), 1)
        let nativeW: Float
        if let mw = selectedAsset?.metadata.pixelWidth, mw > 0 {
            nativeW = Float(mw)
        } else if let frame = activeFrame {
            nativeW = Float(frame.pixelWidth)
        } else {
            return 2.0
        }
        let fittedPixelW = max(1.0, drawW * fit.x)
        return max(1.5, min(16.0, nativeW / fittedPixelW))
    }

    public var formattedZoomPercentage: String {
        let oneToOne = max(0.01, true100PercentZoomScale())
        let pct = Int(((zoomScale / oneToOne) * 100.0).rounded())
        return "\(max(10, pct))%"
    }

    public func toggleZoom100() {
        if zoomScale > 1.05 {
            resetViewportTransform()
        } else {
            zoomScale = true100PercentZoomScale()
            panOffset = .zero
            upgradeToFullSensorIfNeeded()
        }
    }

    public func upgradeToFullSensorIfNeeded() {
        guard let id = selectedAssetID,
              activeFrame?.isFullSensor != true,
              let asset = selectedAsset else { return }
        let maxMetaSide = max(asset.metadata.pixelWidth ?? 0, asset.metadata.pixelHeight ?? 0)
        if maxMetaSide > 4096 || activeFrame.map({ max($0.pixelWidth, $0.pixelHeight) >= 4096 }) == true {
            loadFullResolution(for: id, fullSensorResolution: true)
        }
    }

    // MARK: - Bounded Thumbnail Pipeline

    public func requestThumbnailIfNeeded(for asset: PhotoAsset) {
        if thumbnails[asset.id] != nil {
            touchThumbnailLRU(asset.id)
            return
        }
        guard thumbnailTasks[asset.id] == nil,
              !pendingThumbnailQueue.contains(where: { $0.id == asset.id }) else {
            return
        }
        pendingThumbnailQueue.append(asset)
        pumpThumbnailQueue()
    }

    private func pumpThumbnailQueue() {
        while thumbnailTasks.count < maxConcurrentThumbnailLoads, !pendingThumbnailQueue.isEmpty {
            let asset = pendingThumbnailQueue.removeFirst()
            guard thumbnails[asset.id] == nil, thumbnailTasks[asset.id] == nil else { continue }

            let photoSource = services.photoSource
            thumbnailTasks[asset.id] = Task {
                defer {
                    self.thumbnailTasks[asset.id] = nil
                    self.pumpThumbnailQueue()
                }
                do {
                    let thumb = try await photoSource.loadThumbnail(for: asset, maxPixelSize: 320, fastFormat: false)
                    guard !Task.isCancelled else { return }
                    self.storeThumbnail(thumb, for: asset.id)
                    if self.selectedAssetID == asset.id && self.activeFallbackImage == nil {
                        self.activeFallbackImage = thumb
                    }
                } catch {
                    // Non-fatal in thumbnail lists.
                }
            }
        }
    }

    private func storeThumbnail(_ image: CGImage, for assetID: String) {
        thumbnails[assetID] = image
        touchThumbnailLRU(assetID)
        while thumbnailLRUOrder.count > maxCachedThumbnails {
            let evicted = thumbnailLRUOrder.removeFirst()
            if evicted != selectedAssetID {
                thumbnails.removeValue(forKey: evicted)
            }
        }
    }

    private func touchThumbnailLRU(_ assetID: String) {
        if let idx = thumbnailLRUOrder.firstIndex(of: assetID) {
            thumbnailLRUOrder.remove(at: idx)
        }
        thumbnailLRUOrder.append(assetID)
    }

    // MARK: - Decoupled Progressive Frame Decode

    private func loadFullResolution(for assetID: String, fullSensorResolution: Bool) {
        decodeTask?.cancel()
        guard let asset = assets.first(where: { $0.id == assetID }) else { return }

        isDecodingFullImage = true
        let renderer = services.imageRenderer
        let photoSource = services.photoSource

        decodeTask = Task {
            do {
                // Stage 1 (<15 ms): Display fast preview immediately so canvas never shows a stale photo.
                if self.activeFrameAssetID != assetID {
                    if let existingThumb = self.thumbnails[assetID] {
                        self.activeFallbackImage = existingThumb
                        if let previewFrame = try? await renderer.uploadPreview(existingThumb),
                           !Task.isCancelled, self.selectedAssetID == assetID, self.activeFrameAssetID != assetID {
                            self.activeFrame = previewFrame
                            self.activeFrameAssetID = assetID
                        }
                    } else if let fastThumb = try? await photoSource.loadThumbnail(for: asset, maxPixelSize: 640, fastFormat: true),
                              !Task.isCancelled, self.selectedAssetID == assetID {
                        self.activeFallbackImage = fastThumb
                        if self.activeFrameAssetID != assetID,
                           let previewFrame = try? await renderer.uploadPreview(fastThumb),
                           !Task.isCancelled, self.selectedAssetID == assetID {
                            self.activeFrame = previewFrame
                            self.activeFrameAssetID = assetID
                        }
                    }
                }

                try Task.checkCancellation()

                // Stage 2: Full Tier 2 decode through decoupled `ImageRenderService`.
                let decoded = try await renderer.decodeFrame(for: asset, fullSensor: fullSensorResolution) { progress in
                    Task { @MainActor in
                        if self.selectedAssetID == assetID {
                            self.downloadProgress = progress < 0.99 ? progress : nil
                        }
                    }
                }

                try Task.checkCancellation()
                guard self.selectedAssetID == assetID else { return }

                if let idx = self.assets.firstIndex(where: { $0.id == assetID }) {
                    if let updatedMeta = decoded.updatedMetadata {
                        self.assets[idx].metadata = updatedMeta
                    }
                    if let resolvedName = decoded.resolvedFilename {
                        self.assets[idx].filename = resolvedName
                    }
                }

                self.activeFrame = decoded.frame
                self.activeFrameAssetID = assetID
                self.downloadProgress = nil
                self.isDecodingFullImage = false
            } catch is CancellationError {
                return
            } catch {
                guard self.selectedAssetID == assetID else { return }
                if self.activeFrameAssetID != assetID {
                    self.activeFrame = nil
                }
                self.downloadProgress = nil
                self.isDecodingFullImage = false
                self.errorMessage = error.localizedDescription
                Self.logger.error("Full-res decode failed for \(assetID): \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Decoupled Grouping & Burst Ranking

    private func applyLoadedAssets(_ loaded: [PhotoAsset], generation: UInt64) async {
        groupRefinementTask?.cancel()
        self.assets = loaded
        self.insightsDrilldownFilter = nil
        self.speciesFilterLabel = nil

        guard !loaded.isEmpty else {
            self.groups = []
            return
        }

        let grouper = services.grouper
        let gapSeconds = burstMaxGapSeconds

        // Stage 1 (<50 ms): Immediately paint baseline temporal groups & select the first frame.
        let baselineGroups = await grouper.classifyGroups(
            assets: loaded,
            maxBurstGapSeconds: gapSeconds,
            loadPreview: nil
        )
        guard self.sourceGeneration == generation, !Task.isCancelled else { return }
        self.groups = baselineGroups

        if let firstGroup = baselineGroups.first {
            selectedGroupID = firstGroup.id
            if let firstAsset = firstGroup.primaryAssetID {
                selectAsset(id: firstAsset)
            }
        }

        // Stage 2: Refine multi-signal groups asynchronously with previews, then rank bursts.
        let photoSource = services.photoSource
        groupRefinementTask = Task { [weak self] in
            guard let self else { return }
            let refined = await grouper.classifyGroups(
                assets: loaded,
                maxBurstGapSeconds: gapSeconds
            ) { item in
                try await photoSource.loadThumbnail(for: item, maxPixelSize: 512, fastFormat: false)
            }
            guard self.sourceGeneration == generation, !Task.isCancelled else { return }

            let currentAssetID = self.selectedAssetID
            self.groups = refined

            if let currentAssetID,
               let matchingGroup = refined.first(where: { $0.assetIDs.contains(currentAssetID) }) {
                self.selectedGroupID = matchingGroup.id
            } else if let firstGroup = refined.first {
                self.selectedGroupID = firstGroup.id
                if self.selectedAssetID == nil, let firstAsset = firstGroup.primaryAssetID {
                    self.selectAsset(id: firstAsset)
                }
            }

            self.startBackgroundBurstRanking(generation: generation)
        }
    }

    private func startBackgroundBurstRanking(generation: UInt64) {
        burstScoringTask?.cancel()
        let burstGroups = groups.filter { $0.kind == .burst }
        guard !burstGroups.isEmpty else { return }

        isRankingBursts = true
        let grouper = services.grouper
        let photoSource = services.photoSource
        let activeCatalog = catalog
        let snapshotAssets = assets
        let snapshotGroups = groups

        burstScoringTask = Task.detached(priority: .utility) { [weak self] in
            let ranked = await grouper.rankBursts(assets: snapshotAssets, groups: snapshotGroups) { item in
                try await photoSource.loadThumbnail(for: item, maxPixelSize: 512, fastFormat: false)
            }
            if Task.isCancelled { return }

            if let activeCatalog {
                let lookup = Dictionary(uniqueKeysWithValues: snapshotAssets.map { ($0.id, $0) })
                for (assetID, score) in ranked.scores {
                    if Task.isCancelled { return }
                    if let existing = lookup[assetID] {
                        try? await activeCatalog.saveState(
                            assetID: assetID,
                            pickState: existing.pickState,
                            sharpnessScore: score,
                            speciesLabel: existing.speciesLabel
                        )
                    }
                }
            }

            await MainActor.run {
                guard let self, self.sourceGeneration == generation, !Task.isCancelled else { return }
                for idx in self.assets.indices {
                    if let s = ranked.scores[self.assets[idx].id] {
                        self.assets[idx].sharpnessScore = s
                    }
                }
                let rankedLookup = Dictionary(uniqueKeysWithValues: ranked.groups.map { ($0.id, $0.recommendedAssetID) })
                for gIdx in self.groups.indices {
                    if let rec = rankedLookup[self.groups[gIdx].id] {
                        self.groups[gIdx].recommendedAssetID = rec
                    }
                }
                self.isRankingBursts = false
            }
        }
    }

    private func mergeCatalogState(into loaded: [PhotoAsset]) async -> [PhotoAsset] {
        guard let catalog, !loaded.isEmpty else { return loaded }
        do {
            let saved = try await catalog.loadStates(for: loaded.map(\.id))
            guard !saved.isEmpty else { return loaded }
            return loaded.map { item in
                var copy = item
                if let state = saved[item.id] {
                    copy.pickState = state.pickState
                    copy.sharpnessScore = state.sharpnessScore
                    copy.speciesLabel = state.speciesLabel
                }
                return copy
            }
        } catch {
            Self.logger.error("Failed to read catalog states: \(error.localizedDescription)")
            self.errorMessage = "Could not load saved picks from catalog: \(error.localizedDescription)"
            return loaded
        }
    }

    private func clearCurrentImages() {
        groupRefinementTask?.cancel()
        groupRefinementTask = nil
        decodeTask?.cancel()
        burstScoringTask?.cancel()
        ContextualWorkflowController.shared(for: self).cancelAllOperations(state: self)
        LoupeCompareController.shared(for: self).teardown()
        thumbnailTasks.values.forEach { $0.cancel() }
        thumbnailTasks.removeAll()
        pendingThumbnailQueue.removeAll()
        thumbnails.removeAll()
        thumbnailLRUOrder.removeAll()
        services.imageRenderer.clearCaches()
        assets = []
        groups = []
        focusStackResults.removeAll()
        excludedFocusSliceIDs.removeAll()
        panoramaResults.removeAll()
        speciesPredictions.removeAll()
        insightsDrilldownFilter = nil
        speciesFilterLabel = nil
        activeFrame = nil
        activeFrameAssetID = nil
        activeFallbackImage = nil
        downloadProgress = nil
        isRankingBursts = false
        isCompareModeActive = false
        compareCandidateAssetID = nil
        selectedGroupID = nil
        selectedAssetID = nil
    }
}
