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

/// Smart filter options for narrowing displayed groups from the Apple Photos–style sidebar collections.
public enum GroupFilter: String, CaseIterable, Identifiable, Sendable {
    case all = "All Groups"
    case favorites = "Favorites"
    case picked = "Picked"
    case bursts = "Bursts"
    case focusStacks = "Focus Stacks"
    case panoramas = "Panoramas"
    case singles = "Singles"
    case rejected = "Rejected"

    public var id: String { rawValue }

    /// SF Symbol representing this smart group filter.
    public var systemImage: String {
        switch self {
        case .all: return "square.grid.2x2"
        case .favorites: return "heart"
        case .picked: return "checkmark.circle"
        case .bursts: return "square.stack.3d.down.right"
        case .focusStacks: return "camera.metering.multispot"
        case .panoramas: return "pano"
        case .singles: return "photo"
        case .rejected: return "xmark.circle"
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

    public var assets: [PhotoAsset] = [] {
        didSet {
            rebuildAssetIndexes()
        }
    }
    public var groups: [PhotoGroup] = [] {
        didSet {
            rebuildGroupIndexes()
        }
    }
    public var groupFilter: GroupFilter = .all
    public var insightsDrilldownFilter: InsightsDrilldownFilter?
    public var speciesFilterLabel: String?
    public var speciesFamilyFilterLabel: String?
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
    public var isScanningWildlife: Bool = false
    public var wildlifeScanCompletedCount: Int = 0
    public var wildlifeScanTotalCount: Int = 0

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
        static let autoIdentifyWildlifeOnOpen = "kestrel.settings.autoIdentifyWildlifeOnOpen"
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
    public var autoIdentifyWildlifeOnOpen: Bool = false {
        didSet {
            UserDefaults.standard.set(autoIdentifyWildlifeOnOpen, forKey: PreferenceKey.autoIdentifyWildlifeOnOpen)
        }
    }

    // MARK: - Injected Decoupled Services

    public var services: KestrelServices
    public var viewportProvider: any ViewportSurfaceProvider
    public let undoManager = UndoManager()
    private var catalog: SidecarCatalog?
    private let bootstrapFactory: (@Sendable () async -> (services: KestrelServices, viewport: any ViewportSurfaceProvider))?

    // MARK: - Concurrency, Key Monitor & Bounded LRU Tracking

    @ObservationIgnored private var assetIndexByID: [String: Int] = [:]
    @ObservationIgnored private var cachedAssetsByIDStorage: [String: PhotoAsset]?
    @ObservationIgnored private var groupIndexByID: [String: Int] = [:]
    @ObservationIgnored private var owningGroupIDByAssetID: [String: String] = [:]

    private var sourceGeneration: UInt64 = 0
    private var sourceLoadTask: Task<Void, Never>?
    private var groupRefinementTask: Task<Void, Never>?
    private var activeGroupScoringTask: Task<Void, Never>?
    private var wildlifeScanTask: Task<Void, Never>?
    private var activeWildlifeScanID: UUID?
    private var decodeTask: Task<Void, Never>?
    private var burstScoringTask: Task<Void, Never>?
    private var hudDismissTask: Task<Void, Never>?
    private var keyMonitor: Any?
    private var thumbnailTasks: [String: Task<Void, Never>] = [:]
    private var thumbnailLRUOrder: [String] = []
    private let maxCachedThumbnails = 320
    private let maxConcurrentThumbnailLoads = 6
    private let maxPendingThumbnails = 96
    private var pendingThumbnailQueue: [PhotoAsset] = []

    private func rebuildAssetIndexes() {
        cachedAssetsByIDStorage = nil
        var idxMap: [String: Int] = [:]
        idxMap.reserveCapacity(assets.count)
        for (i, item) in assets.enumerated() where idxMap[item.id] == nil {
            idxMap[item.id] = i
        }
        assetIndexByID = idxMap
    }

    private func rebuildGroupIndexes() {
        var gIdx: [String: Int] = [:]
        gIdx.reserveCapacity(groups.count)
        var ownerMap: [String: String] = [:]
        ownerMap.reserveCapacity(max(groups.count, assets.count))
        for (i, group) in groups.enumerated() {
            if gIdx[group.id] == nil {
                gIdx[group.id] = i
            }
            for assetID in group.assetIDs where ownerMap[assetID] == nil {
                ownerMap[assetID] = group.id
            }
        }
        groupIndexByID = gIdx
        owningGroupIDByAssetID = ownerMap
    }

    /// Cached `O(1)` `[assetID: PhotoAsset]` dictionary invalidated only when `assets` mutates.
    public var assetsByIDSnapshot: [String: PhotoAsset] {
        _ = assets.count
        if let existing = cachedAssetsByIDStorage {
            return existing
        }
        let built = Dictionary(
            assets.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        cachedAssetsByIDStorage = built
        return built
    }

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
        if defaults.object(forKey: PreferenceKey.autoIdentifyWildlifeOnOpen) != nil {
            self.autoIdentifyWildlifeOnOpen = defaults.bool(forKey: PreferenceKey.autoIdentifyWildlifeOnOpen)
        }
    }

    /// Returns the shared `SidecarCatalog` instance, opening and caching it if needed.
    ///
    /// Returns:
    ///   The active `SidecarCatalog` actor backing non-destructive state persistence.
    ///
    /// Throws:
    ///   `SidecarCatalog.CatalogError` if opening the SQLite database fails.
    func resolveCatalog() async throws -> SidecarCatalog {
        if let catalog {
            return catalog
        }
        let opened = try await services.catalogProvider()
        self.catalog = opened
        return opened
    }

    private var preferredWholeLibraryAlbum: LibraryAlbum? {
        photosAlbums.first(where: { $0.title == "All Photos" || $0.title == "Recents" })
            ?? photosAlbums.first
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
        if self.modelPackStatus.isReady {
            // Pre-warm the 4-part Apple Neural Engine encoder & 36,059-species bank off the main actor
            // so clicking Scan Wildlife starts classifying immediately without a 15-20s cold Core ML compile pause.
            let speciesService = self.services.speciesID
            Task.detached(priority: .utility) {
                let warmImg = MockKestrelServices.makePlaceholderImage(width: 64, height: 64, gray: 128)
                let warmAsset = PhotoAsset(
                    id: "__warmup__",
                    filename: "warmup.jpg",
                    origin: .localFile(URL(fileURLWithPath: "/tmp/warmup.jpg"))
                )
                _ = try? await speciesService.identifySpecies(for: warmAsset, preview: warmImg, neighborAssets: [])
            }
        }
        self.photosAccess = services.photoSource.currentAccessState()
        if photosAccess.canRead {
            await refreshPhotosAlbums()
            if activeSource == nil, let preferred = preferredWholeLibraryAlbum {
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

        // Command+Delete (⌘⌫) & Shift+Command+Delete (⇧⌘⌫) safe deletion shortcuts.
        if event.keyCode == 51 {
            let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
            if mods == [.command] {
                deleteSelectedPhotoOrGroup()
                return true
            }
            if mods == [.command, .shift], rejectedAssetCount > 0 {
                deleteAllRejectedAssets()
                return true
            }
        }

        let disallowed: NSEvent.ModifierFlags = [.command, .control, .option]
        guard event.modifierFlags.intersection(disallowed).isEmpty else { return false }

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
        case 53:  // Escape -> Exit Compare, return from Loupe to Gallery, or clear Gallery filters/selection
            if isCompareModeActive {
                isCompareModeActive = false
                return true
            }
            if workspaceMode == .loupe {
                workspaceMode = .gallery
                return true
            }
            if workspaceMode == .gallery {
                if groupFilter != .all
                    || speciesFilterLabel != nil
                    || speciesFamilyFilterLabel != nil
                    || insightsDrilldownFilter != nil {
                    clearAllFilters()
                    return true
                }
                if selectedGroupID != nil {
                    selectedGroupID = nil
                    return true
                }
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
        case ".":
            toggleFavorite()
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

    /// Sorted unique wildlife species names discovered across the active shoot (powers sidebar `Wildlife` filter).
    public var discoveredSpeciesLabels: [String] {
        var names = Set<String>()
        for asset in assets {
            if let pred = speciesPredictions[asset.id] {
                if pred.primary.isWildlife, !pred.primary.commonName.isEmpty {
                    names.insert(pred.primary.commonName)
                }
            } else if let label = asset.speciesLabel, !label.isEmpty {
                names.insert(label)
            }
        }
        return names.sorted()
    }

    /// Sorted unique wildlife taxonomic family names discovered across the active shoot (powers sidebar `Wildlife` filter).
    public var discoveredFamilyLabels: [String] {
        var families = Set<String>()
        for asset in assets {
            if let pred = speciesPredictions[asset.id] {
                guard pred.primary.isWildlife else { continue }
                if let fam = pred.primary.familyName, !fam.isEmpty {
                    families.insert(fam)
                } else if pred.primary.rank == .family {
                    let fam = pred.primary.scientificName.isEmpty ? pred.primary.commonName : pred.primary.scientificName
                    if !fam.isEmpty { families.insert(fam) }
                } else if let savedFam = asset.speciesFamily, !savedFam.isEmpty {
                    families.insert(savedFam)
                }
            } else if let fam = asset.speciesFamily, !fam.isEmpty {
                families.insert(fam)
            }
        }
        return families.sorted()
    }

    /// Number of assets currently flagged as `.rejected` in the active source.
    public var rejectedAssetCount: Int {
        assets.reduce(into: 0) { count, item in
            if item.pickState == .rejected { count += 1 }
        }
    }

    /// Number of assets currently marked as favorite (`isFavorite == true`) in the active source.
    public var favoriteAssetCount: Int {
        assets.reduce(into: 0) { count, item in
            if item.isFavorite { count += 1 }
        }
    }

    /// Live group count for a smart `GroupFilter` row in the sidebar `Media Groups` section.
    ///
    /// Args:
    ///   filter: Smart collection filter to count against `groups`.
    ///
    /// Returns:
    ///   Number of `PhotoGroup` instances matching `filter`.
    public func groupCount(for filter: GroupFilter) -> Int {
        switch filter {
        case .all:
            return groups.count
        case .favorites:
            let favSet = Set(assets.filter(\.isFavorite).map(\.id))
            guard !favSet.isEmpty else { return 0 }
            return groups.reduce(into: 0) { count, grp in
                if grp.assetIDs.contains(where: { favSet.contains($0) }) { count += 1 }
            }
        case .picked:
            let pickedSet = Set(assets.filter { $0.pickState == .picked }.map(\.id))
            guard !pickedSet.isEmpty else { return 0 }
            return groups.reduce(into: 0) { count, grp in
                if grp.assetIDs.contains(where: { pickedSet.contains($0) }) { count += 1 }
            }
        case .bursts:
            return groups.reduce(into: 0) { if $1.kind == .burst { $0 += 1 } }
        case .focusStacks:
            return groups.reduce(into: 0) { if $1.kind == .focusBracket { $0 += 1 } }
        case .panoramas:
            return groups.reduce(into: 0) { if $1.kind == .panorama { $0 += 1 } }
        case .singles:
            return groups.reduce(into: 0) { if $1.kind == .single { $0 += 1 } }
        case .rejected:
            let rejSet = Set(assets.filter { $0.pickState == .rejected }.map(\.id))
            guard !rejSet.isEmpty else { return 0 }
            return groups.reduce(into: 0) { count, grp in
                if grp.assetIDs.contains(where: { rejSet.contains($0) }) { count += 1 }
            }
        }
    }

    /// Resets all active Media Group, Wildlife Family/Species, and Insights drill-down filters.
    public func clearAllFilters() {
        groupFilter = .all
        speciesFilterLabel = nil
        speciesFamilyFilterLabel = nil
        insightsDrilldownFilter = nil
    }

    /// Whether the user is currently viewing a filtered subset or sub-album rather than the whole library.
    public var isViewingSubsetOfLibrary: Bool {
        if groupFilter != .all
            || speciesFilterLabel != nil
            || speciesFamilyFilterLabel != nil
            || insightsDrilldownFilter != nil {
            return true
        }
        if case let .photosAlbum(album) = activeSource,
           album.title != "All Photos" && album.title != "Recents",
           photosAlbums.contains(where: { $0.title == "All Photos" || $0.title == "Recents" }) {
            return true
        }
        return false
    }

    /// Concise human-readable description of the active subset scope (e.g., `"RAW · Picked"`, `"Family: Falconidae"`).
    public var activeScopeSummary: String {
        var parts: [String] = []
        if case let .photosAlbum(album) = activeSource,
           album.title != "All Photos" && album.title != "Recents",
           photosAlbums.contains(where: { $0.title == "All Photos" || $0.title == "Recents" }) {
            parts.append(album.title)
        }
        if groupFilter != .all {
            parts.append(groupFilter.rawValue)
        }
        if let family = speciesFamilyFilterLabel {
            parts.append("Family: \(family)")
        }
        if let species = speciesFilterLabel {
            parts.append(species)
        }
        if let drill = insightsDrilldownFilter {
            parts.append(drill.title)
        }
        return parts.isEmpty ? (activeSource?.displayTitle ?? "All Photos") : parts.joined(separator: " · ")
    }

    /// Clears all filters and switches from any Apple Photos sub-album back to `"All Photos"` / `"Recents"` when available.
    public func showWholeLibrary() {
        clearAllFilters()
        if case let .photosAlbum(album) = activeSource,
           album.title != "All Photos" && album.title != "Recents",
           let wholeAlbum = photosAlbums.first(where: { $0.title == "All Photos" || $0.title == "Recents" }) {
            openPhotosAlbum(wholeAlbum)
        }
    }

    /// Groups matching the active sidebar `groupFilter`, `speciesFamilyFilterLabel`, and `speciesFilterLabel`.
    private func groupsMatchingToolbarAndSpeciesFilters() -> [PhotoGroup] {
        var base: [PhotoGroup]
        switch groupFilter {
        case .all:
            base = groups
        case .favorites:
            let favSet = Set(assets.filter(\.isFavorite).map(\.id))
            base = groups.filter { $0.assetIDs.contains(where: { favSet.contains($0) }) }
        case .picked:
            let pickedSet = Set(assets.filter { $0.pickState == .picked }.map(\.id))
            base = groups.filter { $0.assetIDs.contains(where: { pickedSet.contains($0) }) }
        case .bursts:
            base = groups.filter { $0.kind == .burst }
        case .focusStacks:
            base = groups.filter { $0.kind == .focusBracket }
        case .panoramas:
            base = groups.filter { $0.kind == .panorama }
        case .singles:
            base = groups.filter { $0.kind == .single }
        case .rejected:
            let rejectedSet = Set(assets.filter { $0.pickState == .rejected }.map(\.id))
            base = groups.filter { $0.assetIDs.contains(where: { rejectedSet.contains($0) }) }
        }

        if let family = speciesFamilyFilterLabel {
            let matchingFamilyAssets = Set(assets.filter { asset in
                if asset.speciesFamily == family { return true }
                if let pred = speciesPredictions[asset.id], pred.primary.isWildlife {
                    if pred.primary.familyName == family { return true }
                    if pred.primary.rank == .family {
                        let fam = pred.primary.scientificName.isEmpty ? pred.primary.commonName : pred.primary.scientificName
                        if fam == family { return true }
                    }
                }
                return false
            }.map(\.id))
            base = base.filter { $0.assetIDs.contains(where: { matchingFamilyAssets.contains($0) }) }
        }

        if let species = speciesFilterLabel {
            let matchingAssets = Set(assets.filter { asset in
                if asset.speciesLabel == species { return true }
                if let pred = speciesPredictions[asset.id], pred.primary.isWildlife {
                    return pred.primary.commonName == species
                }
                return false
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
        let lookup = assetsByIDSnapshot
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
        asset(forID: selectedAssetID)
    }

    public var selectedGroup: PhotoGroup? {
        group(forID: selectedGroupID)
    }

    public var displayedFilmstripAssets: [PhotoAsset] {
        if let group = selectedGroup {
            return group.assetIDs.compactMap { asset(forID: $0) }
        }
        return assets
    }

    public func asset(forID id: String?) -> PhotoAsset? {
        guard let id else { return nil }
        _ = assets.count
        guard let idx = assetIndexByID[id], assets.indices.contains(idx) else { return nil }
        return assets[idx]
    }

    public func group(forID id: String?) -> PhotoGroup? {
        guard let id else { return nil }
        _ = groups.count
        guard let idx = groupIndexByID[id], groups.indices.contains(idx) else { return nil }
        return groups[idx]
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
            if activeSource == nil, let preferred = preferredWholeLibraryAlbum {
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
                var loaded = try await photoSource.fetchAlbumAssets(albumID: album.id, limit: 0)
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
        if let owningGroupID = owningGroupIDByAssetID[id],
           selectedGroupID != owningGroupID {
            selectedGroupID = owningGroupID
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
        ensureSelectedGroupScoredIfNeeded()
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
              let idx = assetIndexByID[id],
              assets.indices.contains(idx) else { return }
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

    // MARK: - Live Bi-Directional Favoriting & Safe Reversible Deletion

    private var defaultTargetAssetIDForAction: String? {
        if workspaceMode == .gallery {
            return selectedGroup?.primaryAssetID
        }
        return selectedAssetID
    }

    /// Sets the favorite flag on an asset with full Undo/Redo, `SidecarCatalog` persistence,
    /// and live bi-directional Apple Photos sync via `LibraryExportService.setApplePhotosFavorite`.
    ///
    /// Args:
    ///   isFavorite: Desired favorite state (`true` = Favorited, `false` = Unfavorited).
    ///   targetID: Optional specific `PhotoAsset.id` (defaults to the active photo or group primary photo).
    public func setFavorite(_ isFavorite: Bool, forAssetID targetID: String? = nil) {
        guard let id = targetID ?? defaultTargetAssetIDForAction,
              let idx = assetIndexByID[id],
              assets.indices.contains(idx) else { return }
        let previousFavorite = assets[idx].isFavorite
        guard previousFavorite != isFavorite else { return }

        undoManager.setActionName(isFavorite ? "Favorite Photo" : "Unfavorite Photo")
        undoManager.registerUndo(withTarget: self) { target in
            target.setFavorite(previousFavorite, forAssetID: id)
        }

        assets[idx].isFavorite = isFavorite
        let asset = assets[idx]
        let activeCatalog = catalog
        let exporter = services.exporter

        showTransientHUD(isFavorite ? "Favorited" : "Unfavorited")

        Task {
            if let activeCatalog {
                do {
                    try await activeCatalog.saveState(
                        assetID: asset.id,
                        pickState: asset.pickState,
                        sharpnessUpdate: .unchanged,
                        speciesUpdate: .unchanged,
                        favoriteUpdate: .set(isFavorite)
                    )
                } catch {
                    Self.logger.error("Failed to save favorite state for \(asset.id): \(error.localizedDescription)")
                }
            }

            if case let .photoLibrary(localID) = asset.origin {
                do {
                    try await exporter.setApplePhotosFavorite(localIdentifier: localID, isFavorite: isFavorite)
                } catch {
                    Self.logger.error("Failed to sync Apple Photos favorite for \(localID): \(error.localizedDescription)")
                    if let revertIdx = self.assetIndexByID[asset.id], self.assets.indices.contains(revertIdx) {
                        self.assets[revertIdx].isFavorite = previousFavorite
                    }
                    if let activeCatalog {
                        try? await activeCatalog.saveState(
                            assetID: asset.id,
                            pickState: asset.pickState,
                            sharpnessUpdate: .unchanged,
                            speciesUpdate: .unchanged,
                            favoriteUpdate: .set(previousFavorite)
                        )
                    }
                    self.errorMessage = "Could not sync Favorite with Apple Photos: \(error.localizedDescription)"
                }
            }
        }
    }

    /// Toggles the favorite heart flag on the specified or currently selected photo.
    ///
    /// Args:
    ///   targetID: Optional specific `PhotoAsset.id` (defaults to the active photo or group primary photo).
    public func toggleFavorite(forAssetID targetID: String? = nil) {
        guard let id = targetID ?? defaultTargetAssetIDForAction,
              let asset = asset(forID: id) else { return }
        setFavorite(!asset.isFavorite, forAssetID: id)
    }

    /// Safely deletes the given asset IDs (moving local files to macOS Trash and Apple Photos assets
    /// to Recently Deleted) and prunes in-memory groups, caches, and `SidecarCatalog` rows.
    ///
    /// Args:
    ///   ids: Target `PhotoAsset.id` identifiers to delete.
    ///   confirmLocalTrash: When `true`, presents a native macOS `NSAlert` confirmation before trashing local files.
    ///
    /// Returns:
    ///   Number of assets deleted (`0` if cancelled or empty).
    ///
    /// Note:
    ///   Follows Apple's Human Interface Guidelines (https://developer.apple.com/design/human-interface-guidelines)
    ///   for reversible destructive operations using Finder Trash and Apple Photos Recently Deleted.
    @discardableResult
    public func deleteAssets(ids: [String], confirmLocalTrash: Bool = true) async -> Int {
        var seen = Set<String>()
        let uniqueIDs = ids.filter { seen.insert($0).inserted }
        let targets = uniqueIDs.compactMap { asset(forID: $0) }
        guard !targets.isEmpty else { return 0 }

        let localCount = targets.reduce(into: 0) { if $1.fileURL != nil { $0 += 1 } }
        let photosCount = targets.count - localCount

        if localCount > 0 && confirmLocalTrash {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = targets.count == 1
                ? "Move 1 Photo to Trash?"
                : "Move \(targets.count) Photos to Trash?"
            alert.informativeText = "Files will be moved to the macOS Trash and can be restored from Finder."
            alert.addButton(withTitle: "Move to Trash")
            alert.addButton(withTitle: "Cancel")
            if alert.runModal() != .alertFirstButtonReturn {
                return 0
            }
        }

        let deletedSet = Set(targets.map(\.id))
        let deletedIDs = Array(deletedSet)

        // Compute surviving neighbor group & asset BEFORE removing so selection advances smoothly.
        let oldVisibleGroups = filteredGroups
        var nextNeighborGroupID: String?
        if let currentGID = selectedGroupID {
            if let currentGrp = group(forID: currentGID),
               !currentGrp.assetIDs.allSatisfy({ deletedSet.contains($0) }) {
                nextNeighborGroupID = currentGID
            } else if let gIdx = oldVisibleGroups.firstIndex(where: { $0.id == currentGID }) {
                let forward = oldVisibleGroups[(gIdx + 1)...].first { grp in
                    !grp.assetIDs.allSatisfy { deletedSet.contains($0) }
                }
                let backward = oldVisibleGroups[..<gIdx].last { grp in
                    !grp.assetIDs.allSatisfy { deletedSet.contains($0) }
                }
                nextNeighborGroupID = (forward ?? backward)?.id
            }
        }

        let flatVisibleAssetIDs = !oldVisibleGroups.isEmpty
            ? oldVisibleGroups.flatMap(\.assetIDs)
            : assets.map(\.id)
        var nextNeighborAssetID: String?
        if let currentAID = selectedAssetID {
            if !deletedSet.contains(currentAID) {
                nextNeighborAssetID = currentAID
            } else if let aIdx = flatVisibleAssetIDs.firstIndex(of: currentAID) {
                let forward = flatVisibleAssetIDs[(aIdx + 1)...].first { !deletedSet.contains($0) }
                let backward = flatVisibleAssetIDs[..<aIdx].last { !deletedSet.contains($0) }
                nextNeighborAssetID = forward ?? backward
            }
        }

        let deletedCount: Int
        do {
            deletedCount = try await services.exporter.deleteAssets(targets)
        } catch is CancellationError {
            return 0
        } catch {
            Self.logger.error("Delete assets failed: \(error.localizedDescription)")
            errorMessage = "Could not delete photos: \(error.localizedDescription)"
            return 0
        }
        guard deletedCount > 0 else { return 0 }

        try? await catalog?.removeStates(for: deletedIDs)

        for id in deletedIDs {
            thumbnailTasks[id]?.cancel()
            thumbnailTasks.removeValue(forKey: id)
            thumbnails.removeValue(forKey: id)
            speciesPredictions.removeValue(forKey: id)
        }
        thumbnailLRUOrder.removeAll { deletedSet.contains($0) }
        pendingThumbnailQueue.removeAll { deletedSet.contains($0.id) }

        if let activeID = activeFrameAssetID, deletedSet.contains(activeID) {
            decodeTask?.cancel()
            activeFrame = nil
            activeFrameAssetID = nil
            activeFallbackImage = nil
            isDecodingFullImage = false
        }

        for grp in groups where grp.assetIDs.contains(where: { deletedSet.contains($0) }) {
            focusStackResults.removeValue(forKey: grp.id)
            panoramaResults.removeValue(forKey: grp.id)
            if var excluded = excludedFocusSliceIDs[grp.id] {
                excluded.subtract(deletedSet)
                excludedFocusSliceIDs[grp.id] = excluded.isEmpty ? nil : excluded
            }
        }

        assets = assets.filter { !deletedSet.contains($0.id) }

        var nextGroups: [PhotoGroup] = []
        nextGroups.reserveCapacity(groups.count)
        for var grp in groups {
            if grp.assetIDs.contains(where: { deletedSet.contains($0) }) {
                grp.assetIDs.removeAll { deletedSet.contains($0) }
                if grp.assetIDs.isEmpty {
                    continue
                }
                if grp.assetIDs.count == 1 {
                    grp.kind = .single
                    grp.recommendedAssetID = nil
                } else if let rec = grp.recommendedAssetID, deletedSet.contains(rec) {
                    let remainingMembers = grp.assetIDs.compactMap { asset(forID: $0) }
                    grp.recommendedAssetID = remainingMembers
                        .filter { $0.sharpnessScore != nil }
                        .max(by: { ($0.sharpnessScore ?? 0) < ($1.sharpnessScore ?? 0) })?.id
                }
            }
            nextGroups.append(grp)
        }
        groups = nextGroups

        if let cand = compareCandidateAssetID, deletedSet.contains(cand) {
            compareCandidateAssetID = nil
        }

        if assets.isEmpty {
            selectedGroupID = nil
            selectedAssetID = nil
            isCompareModeActive = false
        } else if workspaceMode == .gallery {
            if selectedGroupID != nil {
                if let survivingGroup = nextNeighborGroupID.flatMap({ group(forID: $0) })
                    ?? filteredGroups.first
                    ?? groups.first {
                    selectGroup(survivingGroup)
                } else {
                    selectedGroupID = nil
                }
            }
        } else {
            if let nextAID = nextNeighborAssetID, asset(forID: nextAID) != nil {
                selectAsset(id: nextAID, forceReload: true)
            } else if let fallbackGroup = filteredGroups.first ?? groups.first,
                      let primary = fallbackGroup.primaryAssetID {
                selectGroup(fallbackGroup)
                selectAsset(id: primary, forceReload: true)
            } else if let firstAsset = assets.first {
                selectAsset(id: firstAsset.id, forceReload: true)
            }
            if (selectedGroup?.count ?? 0) < 2 {
                isCompareModeActive = false
            }
        }

        let noun = deletedCount == 1 ? "Photo" : "Photos"
        if photosCount > 0 && localCount == 0 {
            showTransientHUD("Moved \(deletedCount) \(noun) to Recently Deleted")
        } else {
            showTransientHUD("Moved \(deletedCount) \(noun) to Trash")
        }
        return deletedCount
    }

    /// Deletes the selected group in `Gallery` mode or the selected single photo in `Loupe` mode (`⌘⌫`).
    ///
    /// Args:
    ///   confirmLocalTrash: Whether to show a confirmation dialog for local filesystem photos.
    public func deleteSelectedPhotoOrGroup(confirmLocalTrash: Bool = true) {
        let targetIDs: [String]
        switch workspaceMode {
        case .gallery:
            guard let group = selectedGroup else { return }
            targetIDs = group.assetIDs
        case .loupe, .insights:
            guard let id = selectedAssetID else { return }
            targetIDs = [id]
        }
        guard !targetIDs.isEmpty else { return }
        Task {
            _ = await deleteAssets(ids: targetIDs, confirmLocalTrash: confirmLocalTrash)
        }
    }

    /// Batch-deletes every photo currently marked as `.rejected` (`X`) (`⇧⌘⌫`).
    ///
    /// Args:
    ///   confirmLocalTrash: Whether to show a confirmation dialog for local filesystem photos.
    public func deleteAllRejectedAssets(confirmLocalTrash: Bool = true) {
        let rejectedIDs = assets.filter { $0.pickState == .rejected }.map(\.id)
        guard !rejectedIDs.isEmpty else { return }
        Task {
            _ = await deleteAssets(ids: rejectedIDs, confirmLocalTrash: confirmLocalTrash)
        }
    }

    // MARK: - Group-First Manual & Automatic Wildlife Auto-Identification

    private func isGroupWildlifeScanned(_ group: PhotoGroup, lookup: [String: PhotoAsset]) -> Bool {
        guard !group.assetIDs.isEmpty else { return true }
        for memberID in group.assetIDs {
            if speciesPredictions[memberID] != nil {
                return true
            }
            if let member = lookup[memberID] {
                if member.wildlifeScanCompleted {
                    return true
                }
                if let label = member.speciesLabel, !label.isEmpty {
                    return true
                }
            }
        }
        return false
    }

    /// Number of unscanned photo groups eligible for batch wildlife identification.
    public var unscannedWildlifeGroupCount: Int {
        let lookup = assetsByIDSnapshot
        let filteredPool = filteredGroups
        let filteredUnscanned = filteredPool.reduce(into: 0) { count, grp in
            if !isGroupWildlifeScanned(grp, lookup: lookup) { count += 1 }
        }
        if filteredUnscanned > 0 || (speciesFilterLabel == nil && speciesFamilyFilterLabel == nil) {
            return filteredUnscanned
        }
        return groups.reduce(into: 0) { count, grp in
            if !isGroupWildlifeScanned(grp, lookup: lookup) { count += 1 }
        }
    }

    /// Cancels any active batch wildlife identification scan.
    public func cancelWildlifeScan() {
        wildlifeScanTask?.cancel()
        wildlifeScanTask = nil
        activeWildlifeScanID = nil
        isScanningWildlife = false
    }

    /// Runs wildlife identification on the currently selected photo (in `Loupe`) or selected group (in `Gallery`).
    public func identifyWildlifeInSelectedPhoto() {
        if workspaceMode == .gallery, let group = selectedGroup {
            identifyWildlife(inGroup: group)
        } else if let asset = selectedAsset {
            InspectorSpeciesController.shared(for: self).identifySpecies(for: asset, state: self)
        }
    }

    /// Identifies wildlife on a group's keyframe and applies the resulting species & family across the group.
    ///
    /// Args:
    ///   group: Target `PhotoGroup` to classify.
    public func identifyWildlife(inGroup group: PhotoGroup) {
        guard let keyID = group.primaryAssetID ?? group.assetIDs.first,
              let keyAsset = asset(forID: keyID) else { return }
        InspectorSpeciesController.shared(for: self).identifySpeciesForGroup(
            group: group,
            keyAsset: keyAsset,
            state: self
        )
    }

    /// Resets scan completion markers across the active view (or all groups) and re-runs group-first wildlife identification.
    public func rescanAllWildlife() {
        cancelWildlifeScan()
        let targetGroups = !filteredGroups.isEmpty ? filteredGroups : groups
        let targetAssetIDs = Set(targetGroups.flatMap(\.assetIDs))
        guard !targetAssetIDs.isEmpty else { return }

        for idx in assets.indices where targetAssetIDs.contains(assets[idx].id) {
            assets[idx].wildlifeScanCompleted = false
            assets[idx].speciesLabel = nil
            assets[idx].speciesFamily = nil
            speciesPredictions.removeValue(forKey: assets[idx].id)
        }
        scanUnscannedWildlife(automaticBackground: false)
    }

    /// Scans unscanned photo groups newest-first, running one keyframe wildlife classification per group
    /// and propagating wildlife species & family labels across member frames while marking non-wildlife
    /// groups as scanned so they are never tagged or re-scanned.
    ///
    /// Args:
    ///   automaticBackground: When `true`, scans all groups in the background using local-only thumbnails
    ///     (`allowNetworkAccess: false`), skipping cloud-evicted groups without marking them scanned.
    public func scanUnscannedWildlife(automaticBackground: Bool = false) {
        wildlifeScanTask?.cancel()

        let lookup = assetsByIDSnapshot
        let candidatePool: [PhotoGroup]
        if automaticBackground {
            candidatePool = groups
        } else {
            let visible = filteredGroups
            let visibleHasUnscanned = visible.contains { !isGroupWildlifeScanned($0, lookup: lookup) }
            candidatePool = visibleHasUnscanned ? visible : groups
        }

        let unscanned = candidatePool.filter { !isGroupWildlifeScanned($0, lookup: lookup) }
        guard !unscanned.isEmpty else {
            isScanningWildlife = false
            if !automaticBackground && !groups.isEmpty {
                showTransientHUD("All Wildlife Identified")
            }
            return
        }

        // Order newest-first so recent sightings populate immediately.
        let targets = Array(unscanned.reversed())
        let gen = sourceGeneration
        let scanID = UUID()
        activeWildlifeScanID = scanID
        isScanningWildlife = true
        wildlifeScanTotalCount = targets.count
        wildlifeScanCompletedCount = 0

        let photoSource = services.photoSource
        let speciesService = services.speciesID

        wildlifeScanTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.activeWildlifeScanID == scanID {
                    self.isScanningWildlife = false
                    self.activeWildlifeScanID = nil
                }
            }

            let activeCatalog = try? await self.resolveCatalog()

            for targetGroup in targets {
                guard self.sourceGeneration == gen, !Task.isCancelled else { break }

                let currentGroup = self.group(forID: targetGroup.id) ?? targetGroup
                if self.isGroupWildlifeScanned(currentGroup, lookup: self.assetsByIDSnapshot) {
                    self.wildlifeScanCompletedCount += 1
                    continue
                }

                guard let keyAssetID = currentGroup.primaryAssetID ?? currentGroup.assetIDs.first,
                      let keyAsset = self.asset(forID: keyAssetID) else {
                    self.wildlifeScanCompletedCount += 1
                    continue
                }

                let preview: CGImage
                do {
                    preview = try await photoSource.loadThumbnail(
                        for: keyAsset,
                        maxPixelSize: 1024,
                        fastFormat: false,
                        allowNetworkAccess: !automaticBackground
                    )
                } catch is CancellationError {
                    break
                } catch {
                    if automaticBackground {
                        // Cloud-evicted asset during automatic local-only scan: leave unscanned for manual scan.
                        self.wildlifeScanCompletedCount += 1
                        await Task.yield()
                        continue
                    } else if let cached = self.thumbnails[keyAsset.id] {
                        preview = cached
                    } else {
                        self.wildlifeScanCompletedCount += 1
                        await Task.yield()
                        continue
                    }
                }

                guard self.sourceGeneration == gen, !Task.isCancelled else { break }

                let neighbors = currentGroup.assetIDs.compactMap { memberID -> PhotoAsset? in
                    guard memberID != keyAsset.id else { return nil }
                    return self.asset(forID: memberID)
                }

                let prediction: SpeciesPrediction
                do {
                    prediction = try await speciesService.identifySpecies(
                        for: keyAsset,
                        preview: preview,
                        neighborAssets: neighbors
                    )
                } catch is CancellationError {
                    break
                } catch {
                    Self.logger.error("Wildlife scan failed for group \(currentGroup.id): \(error.localizedDescription)")
                    self.wildlifeScanCompletedCount += 1
                    await Task.yield()
                    continue
                }

                guard self.sourceGeneration == gen, !Task.isCancelled else { break }

                let isWildlife = prediction.primary.isWildlife
                let resolvedFamily: String?
                if isWildlife {
                    if let fam = prediction.primary.familyName, !fam.isEmpty {
                        resolvedFamily = fam
                    } else if prediction.primary.rank == .family {
                        let fam = prediction.primary.scientificName.isEmpty
                            ? prediction.primary.commonName
                            : prediction.primary.scientificName
                        resolvedFamily = fam.isEmpty ? nil : fam
                    } else {
                        resolvedFamily = nil
                    }
                } else {
                    resolvedFamily = nil
                }

                var persistItems: [(id: String, pickState: PickState)] = []
                for memberID in currentGroup.assetIDs {
                    if let aIdx = self.assetIndexByID[memberID], self.assets.indices.contains(aIdx) {
                        self.assets[aIdx].wildlifeScanCompleted = true
                        if isWildlife {
                            self.assets[aIdx].speciesLabel = prediction.primary.commonName
                            self.assets[aIdx].speciesFamily = resolvedFamily
                            self.speciesPredictions[memberID] = prediction
                        }
                        persistItems.append((memberID, self.assets[aIdx].pickState))
                    }
                }

                if let activeCatalog, !persistItems.isEmpty {
                    let speciesUpdate: CatalogFieldUpdate<String> = isWildlife
                        ? .set(prediction.primary.commonName)
                        : .unchanged
                    let familyUpdate: CatalogFieldUpdate<String> = isWildlife
                        ? .set(resolvedFamily)
                        : .unchanged
                    for item in persistItems {
                        try? await activeCatalog.saveState(
                            assetID: item.id,
                            pickState: item.pickState,
                            sharpnessUpdate: .unchanged,
                            speciesUpdate: speciesUpdate,
                            favoriteUpdate: .unchanged,
                            familyUpdate: familyUpdate,
                            wildlifeScannedUpdate: .set(true)
                        )
                    }
                }

                self.wildlifeScanCompletedCount += 1
                await Task.yield()
            }

            if self.sourceGeneration == gen, !Task.isCancelled, !automaticBackground {
                self.showTransientHUD("Wildlife Identification Complete")
            }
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

    // MARK: - Bounded Thumbnail Pipeline (LIFO Viewport Prioritization)

    public func requestThumbnailIfNeeded(for asset: PhotoAsset) {
        if thumbnails[asset.id] != nil {
            touchThumbnailLRU(asset.id)
            return
        }
        guard thumbnailTasks[asset.id] == nil else {
            return
        }
        if let existingIdx = pendingThumbnailQueue.firstIndex(where: { $0.id == asset.id }) {
            pendingThumbnailQueue.remove(at: existingIdx)
        } else if pendingThumbnailQueue.count >= maxPendingThumbnails {
            // Drop oldest off-screen queued tile when scrolling rapidly across large 20,000+ photo libraries.
            pendingThumbnailQueue.removeFirst()
        }
        pendingThumbnailQueue.append(asset)
        pumpThumbnailQueue()
    }

    private func pumpThumbnailQueue() {
        while thumbnailTasks.count < maxConcurrentThumbnailLoads, !pendingThumbnailQueue.isEmpty {
            // LIFO: serve the tiles currently on screen first after a rapid scroll jump.
            let asset = pendingThumbnailQueue.removeLast()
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
        guard let asset = asset(forID: assetID) else { return }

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

                if let idx = self.assetIndexByID[assetID], self.assets.indices.contains(idx) {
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

    // MARK: - Decoupled Progressive Grouping & Chunked Burst Ranking

    private struct EpisodeSlice {
        let range: Range<Int>
        var isMultiFrameCandidate: Bool { range.count > 1 }
    }

    /// Partitions chronologically ordered assets into self-contained episode slices separated by >12s gaps
    /// so chunked Vision multi-signal refinement never splits across a focus-bracket or panorama boundary.
    private nonisolated static func buildEpisodeSlices(
        for sortedAssets: [PhotoAsset],
        episodeGapSeconds: TimeInterval
    ) -> [EpisodeSlice] {
        guard !sortedAssets.isEmpty else { return [] }
        var slices: [EpisodeSlice] = []
        var sliceStart = 0
        for idx in 1..<sortedAssets.count {
            let prevDate = sortedAssets[idx - 1].metadata.captureDate
            let currDate = sortedAssets[idx].metadata.captureDate
            let shouldSplit: Bool
            if let p = prevDate, let c = currDate {
                shouldSplit = abs(c.timeIntervalSince(p)) > episodeGapSeconds
            } else {
                shouldSplit = true
            }
            if shouldSplit {
                slices.append(EpisodeSlice(range: sliceStart..<idx))
                sliceStart = idx
            }
        }
        slices.append(EpisodeSlice(range: sliceStart..<sortedAssets.count))
        return slices
    }

    private func applyLoadedAssets(_ loaded: [PhotoAsset], generation: UInt64) async {
        groupRefinementTask?.cancel()
        activeGroupScoringTask?.cancel()
        burstScoringTask?.cancel()
        cancelWildlifeScan()
        self.assets = loaded
        self.insightsDrilldownFilter = nil
        self.speciesFilterLabel = nil
        self.speciesFamilyFilterLabel = nil

        guard !loaded.isEmpty else {
            self.groups = []
            return
        }

        let grouper = services.grouper
        let gapSeconds = burstMaxGapSeconds

        // Stage 1 (<50-100 ms even on 25,000+ photos): Immediately paint baseline temporal groups.
        let baselineGroups = await grouper.classifyGroups(
            assets: loaded,
            maxBurstGapSeconds: gapSeconds,
            loadPreview: nil
        )
        guard self.sourceGeneration == generation, !Task.isCancelled else { return }
        self.groups = baselineGroups

        // For Smart Albums (Recents, RAW, Favorites), select the newest group at the bottom just like Apple Photos;
        // for shoot folders and user albums, start at the first group.
        let prefersNewestInitialSelection: Bool
        if case let .photosAlbum(album) = activeSource {
            prefersNewestInitialSelection = album.isSmartAlbum
        } else {
            prefersNewestInitialSelection = false
        }
        let initialGroup = prefersNewestInitialSelection ? baselineGroups.last : baselineGroups.first
        if let initialGroup {
            selectedGroupID = initialGroup.id
            if let initialAsset = initialGroup.primaryAssetID {
                selectAsset(id: initialAsset)
            }
        }

        // Stage 2 + 3: Stream Vision multi-signal refinement & burst ranking in newest-first local-only chunks
        // of up to 12 multi-frame episodes so 20,000+ photo libraries stay responsive and never trigger mass iCloud pulls.
        let episodeGap = max(12.0, gapSeconds)
        let slices = Self.buildEpisodeSlices(for: loaded, episodeGapSeconds: episodeGap)

        struct RefinementChunk {
            let sliceIndices: [Int]
            let assetRange: Range<Int>
            let hasMultiFrameEpisode: Bool
        }

        var chunks: [RefinementChunk] = []
        var currentIndices: [Int] = []
        var multiFrameCount = 0
        let maxMultiFrameEpisodesPerChunk = 12

        for (sIdx, slice) in slices.enumerated() {
            currentIndices.append(sIdx)
            if slice.isMultiFrameCandidate {
                multiFrameCount += 1
            }
            if multiFrameCount >= maxMultiFrameEpisodesPerChunk {
                let firstStart = slices[currentIndices[0]].range.lowerBound
                let lastEnd = slices[currentIndices[currentIndices.count - 1]].range.upperBound
                chunks.append(
                    RefinementChunk(
                        sliceIndices: currentIndices,
                        assetRange: firstStart..<lastEnd,
                        hasMultiFrameEpisode: true
                    )
                )
                currentIndices.removeAll(keepingCapacity: true)
                multiFrameCount = 0
            }
        }
        if !currentIndices.isEmpty {
            let firstStart = slices[currentIndices[0]].range.lowerBound
            let lastEnd = slices[currentIndices[currentIndices.count - 1]].range.upperBound
            chunks.append(
                RefinementChunk(
                    sliceIndices: currentIndices,
                    assetRange: firstStart..<lastEnd,
                    hasMultiFrameEpisode: multiFrameCount > 0
                )
            )
        }

        let multiFrameChunkIndices = chunks.indices.filter { chunks[$0].hasMultiFrameEpisode }
        guard !multiFrameChunkIndices.isEmpty else {
            if self.autoIdentifyWildlifeOnOpen {
                self.scanUnscannedWildlife(automaticBackground: true)
            }
            return
        }

        // Order chunks newest-first, boosting whichever chunk contains the user's currently selected asset to #1.
        let selectedIdx = selectedAssetID.flatMap { assetIndexByID[$0] }
        var executionOrder = Array(multiFrameChunkIndices.reversed())
        if let selectedIdx,
           let priorityPos = executionOrder.firstIndex(where: { chunks[$0].assetRange.contains(selectedIdx) }),
           priorityPos > 0 {
            let boosted = executionOrder.remove(at: priorityPos)
            executionOrder.insert(boosted, at: 0)
        }

        let photoSource = services.photoSource
        let activeCatalog = catalog
        isRankingBursts = true

        groupRefinementTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.sourceGeneration == generation {
                    self.isRankingBursts = false
                }
            }

            // Initialize per-chunk group segments from Stage 1 baseline groups so refined chunks splice cleanly in O(chunks).
            var groupsByChunk: [[PhotoGroup]] = chunks.map { chunk in
                let chunkAssets = Array(loaded[chunk.assetRange])
                let idSet = Set(chunkAssets.map(\.id))
                return baselineGroups.filter { grp in
                    guard let firstID = grp.assetIDs.first else { return false }
                    return idSet.contains(firstID)
                }
            }

            for chunkIndex in executionOrder {
                guard self.sourceGeneration == generation, !Task.isCancelled else { return }
                let chunk = chunks[chunkIndex]
                // Pull latest asset metadata/scores (in case catalog or on-demand scoring already populated scores).
                let chunkAssets = Array(self.assets[chunk.assetRange])

                let refinedChunkGroups = await Task.detached(priority: .utility) {
                    await grouper.classifyGroups(
                        assets: chunkAssets,
                        maxBurstGapSeconds: gapSeconds
                    ) { item in
                        try await photoSource.loadThumbnail(
                            for: item,
                            maxPixelSize: 384,
                            fastFormat: false,
                            allowNetworkAccess: false
                        )
                    }
                }.value

                guard self.sourceGeneration == generation, !Task.isCancelled else { return }

                // Rank only multi-frame bursts in this chunk that lack persisted sharpness scores.
                let unrankedBursts = refinedChunkGroups.filter { grp in
                    guard grp.kind == .burst, grp.assetIDs.count > 1 else { return false }
                    return grp.recommendedAssetID == nil
                }

                var finalChunkGroups = refinedChunkGroups
                var newChunkScores: [String: Double] = [:]

                if !unrankedBursts.isEmpty {
                    let rankedResult = await Task.detached(priority: .utility) {
                        await grouper.rankBursts(
                            assets: chunkAssets,
                            groups: unrankedBursts
                        ) { item in
                            try await photoSource.loadThumbnail(
                                for: item,
                                maxPixelSize: 384,
                                fastFormat: false,
                                allowNetworkAccess: false
                            )
                        }
                    }.value

                    if Task.isCancelled || self.sourceGeneration != generation { return }
                    newChunkScores = rankedResult.scores
                    let recByGroupID = Dictionary(
                        uniqueKeysWithValues: rankedResult.groups.map { ($0.id, $0.recommendedAssetID) }
                    )
                    for idx in finalChunkGroups.indices {
                        if let rec = recByGroupID[finalChunkGroups[idx].id] {
                            finalChunkGroups[idx].recommendedAssetID = rec
                        }
                    }

                    if let activeCatalog, !newChunkScores.isEmpty {
                        let scoresToPersist = newChunkScores
                        let chunkLookup = Dictionary(
                            chunkAssets.map { ($0.id, $0) },
                            uniquingKeysWith: { first, _ in first }
                        )
                        Task.detached(priority: .background) {
                            for (assetID, score) in scoresToPersist {
                                if let existing = chunkLookup[assetID] {
                                    try? await activeCatalog.saveState(
                                        assetID: assetID,
                                        pickState: existing.pickState,
                                        sharpnessScore: score,
                                        speciesLabel: existing.speciesLabel
                                    )
                                }
                            }
                        }
                    }
                }

                guard self.sourceGeneration == generation, !Task.isCancelled else { return }

                for (assetID, score) in newChunkScores {
                    if let aIdx = self.assetIndexByID[assetID], self.assets.indices.contains(aIdx) {
                        self.assets[aIdx].sharpnessScore = score
                    }
                }

                groupsByChunk[chunkIndex] = finalChunkGroups
                let currentAssetID = self.selectedAssetID
                self.groups = groupsByChunk.flatMap { $0 }

                if let currentAssetID,
                   let ownerGroupID = self.owningGroupIDByAssetID[currentAssetID] {
                    self.selectedGroupID = ownerGroupID
                }

                await Task.yield()
            }

            if self.sourceGeneration == generation, !Task.isCancelled, self.autoIdentifyWildlifeOnOpen {
                self.scanUnscannedWildlife(automaticBackground: true)
            }
        }
    }

    /// Scores the user's actively selected multi-frame burst on demand (with iCloud network access allowed)
    /// when selecting an older or cloud-evicted burst before background chunk scoring has populated its crown.
    private func ensureSelectedGroupScoredIfNeeded() {
        guard let activeGroup = selectedGroup,
              activeGroup.kind == .burst,
              activeGroup.assetIDs.count > 1,
              activeGroup.recommendedAssetID == nil else {
            return
        }

        let targetGroupID = activeGroup.id
        let memberAssets = activeGroup.assetIDs.compactMap { asset(forID: $0) }
        guard memberAssets.count > 1 else { return }

        activeGroupScoringTask?.cancel()
        let generation = sourceGeneration
        let grouper = services.grouper
        let photoSource = services.photoSource
        let activeCatalog = catalog

        activeGroupScoringTask = Task { [weak self] in
            guard let self else { return }
            let ranked = await Task.detached(priority: .userInitiated) {
                await grouper.rankBursts(
                    assets: memberAssets,
                    groups: [activeGroup]
                ) { item in
                    try await photoSource.loadThumbnail(
                        for: item,
                        maxPixelSize: 512,
                        fastFormat: false,
                        allowNetworkAccess: true
                    )
                }
            }.value

            guard self.sourceGeneration == generation, !Task.isCancelled else { return }
            for (assetID, score) in ranked.scores {
                if let aIdx = self.assetIndexByID[assetID], self.assets.indices.contains(aIdx) {
                    self.assets[aIdx].sharpnessScore = score
                }
            }
            if let recommended = ranked.groups.first?.recommendedAssetID,
               let gIdx = self.groupIndexByID[targetGroupID],
               self.groups.indices.contains(gIdx) {
                self.groups[gIdx].recommendedAssetID = recommended
            }

            if let activeCatalog, !ranked.scores.isEmpty {
                let lookup = Dictionary(memberAssets.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
                Task.detached(priority: .utility) {
                    for (assetID, score) in ranked.scores {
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
                    let isStaleKingdomLabel = state.speciesLabel?.hasSuffix("(Kingdom)") == true
                        || state.speciesLabel == "No Wildlife Detected"
                    if !isStaleKingdomLabel {
                        copy.speciesLabel = state.speciesLabel
                        if let fam = state.speciesFamily {
                            copy.speciesFamily = fam
                        }
                        if state.wildlifeScanCompleted {
                            copy.wildlifeScanCompleted = true
                        }
                    }
                    if let fav = state.isFavorite {
                        copy.isFavorite = fav
                    }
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
        activeGroupScoringTask?.cancel()
        activeGroupScoringTask = nil
        cancelWildlifeScan()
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
        speciesFamilyFilterLabel = nil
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
