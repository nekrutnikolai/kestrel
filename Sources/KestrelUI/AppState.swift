import AppKit
import CoreGraphics
import Foundation
import KestrelCompute
import KestrelCore
import KestrelML
import KestrelPhotos
import Metal
import SwiftUI
import os
import simd

/// Represents the active photo source selected in the Kestrel sidebar.
public enum SidebarSource: Hashable, Sendable {
    /// An album inside the user's Apple Photos Library (`PhotoKit`).
    case photosAlbum(PhotosAlbum)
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
    case singles = "Singles"
    case picked = "Picked"

    public var id: String { rawValue }

    /// SF Symbol representing this smart group filter.
    public var systemImage: String {
        switch self {
        case .all: return "square.grid.2x2"
        case .bursts: return "square.stack.3d.down.right"
        case .singles: return "photo"
        case .picked: return "checkmark.circle"
        }
    }
}

/// Configurable master export formats exposed in Kestrel's macOS Settings (`⌘,`) window.
public enum ExportMasterFormat: String, CaseIterable, Identifiable, Sendable {
    case heif10Bit = "10-bit HEIF (Recommended)"
    case tiff16Bit = "16-bit TIFF"
    case jpegFull = "Full-Quality JPEG"

    public var id: String { rawValue }
}

/// Root `@MainActor` observable coordinator driving Kestrel's workspace, non-blocking startup,
/// two-stage progressive Metal RAW pipeline, PhotoKit browsing, continuous cross-group culling,
/// and background burst sharpness ranking.
///
/// Designed around Apple's Human Interface Guidelines for macOS launching and responsive loading
/// (https://developer.apple.com/design/human-interface-guidelines): `init()` performs zero blocking
/// GPU, SQLite, or PhotoKit work so the main window mounts in `< 50 ms`, while `bootstrap()`
/// initializes subsystems asynchronously off the main actor.
@MainActor
@Observable
public final class KestrelAppState {
    private static let logger = Logger(subsystem: "com.nekrutnikolai.kestrel", category: "AppState")

    // MARK: - Source & Sidebar Expansion State

    public var isBootstrapped: Bool = false
    public var isRefreshingAlbums: Bool = false
    public var photosAccess: PhotosAccessState = .notDetermined
    public var photosAlbums: [PhotosAlbum] = []
    public var recentFolders: [URL] = []
    public var activeSource: SidebarSource?
    public var isPhotosSectionExpanded: Bool = true
    public var isFoldersSectionExpanded: Bool = true
    public var isDropTargeted: Bool = false

    // MARK: - Asset & Group State

    public var assets: [PhotoAsset] = []
    public var groups: [PhotoGroup] = []
    public var groupFilter: GroupFilter = .all
    public var selectedGroupID: String?
    public var selectedAssetID: String?

    // MARK: - Progressive Image & GPU Cache State

    public var thumbnails: [String: CGImage] = [:]
    public var activeTexture: MTLTexture?
    public var activeTextureAssetID: String?
    public var activeTextureIsFullSensor: Bool = false
    public var activeFallbackImage: CGImage?

    // MARK: - Calm Progress, HUD & Diagnostics State

    public var isLoadingSource: Bool = false
    public var isDecodingFullImage: Bool = false
    public var isRankingBursts: Bool = false
    public var downloadProgress: Double?
    public var transientHUDMessage: String?
    public var errorMessage: String?

    // MARK: - Viewport & Inspector State (Canvas-First: Inspector Hidden on Cold Launch)

    public var showInspector: Bool = false
    public var zoomScale: Float = 1.0
    public var panOffset: SIMD2<Float> = .zero
    public var exposureEV: Float = 0.0
    public var showFocusPeaking: Bool = false
    public var viewportDrawableSize: CGSize = CGSize(width: 1600, height: 1200)

    // MARK: - Settings State

    public var preferredExportFormat: ExportMasterFormat = .heif10Bit
    public var burstMaxGapSeconds: Double = 2.0

    // MARK: - Subsystems

    public private(set) var metalContext: MetalContext?
    private var textureCache = TextureCache(maxBytes: 512 * 1024 * 1024)
    private let rawDecoder = AppleRAWDecoder()
    private let folderScanner = FolderScanner(maxConcurrentFiles: 12)
    private let visionAnalyzer = VisionAnalyzer()
    private let photosService = PhotosLibraryService()
    private var catalog: SidecarCatalog?

    // MARK: - Concurrency, Key Monitor & Bounded LRU Tracking

    private var sourceGeneration: UInt64 = 0
    private var sourceLoadTask: Task<Void, Never>?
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
    /// Call `bootstrap()` from the root view's `.task` modifier immediately after first window mount.
    public init() {}

    /// Asynchronously initializes Metal shaders, the WAL SQLite catalog, key monitor, and initial Photos albums off `@MainActor`.
    public func bootstrap() async {
        guard !isBootstrapped else { return }
        isBootstrapped = true
        installWindowKeyMonitorIfNeeded()

        async let metalTask: MetalContext? = try? await MetalContext.createAsync()
        async let catalogTask: Result<SidecarCatalog, Error> = await Task.detached(priority: .userInitiated) {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            let dbURL = appSupport.appendingPathComponent("Kestrel/catalog.sqlite")
            return Result { try SidecarCatalog(databaseURL: dbURL) }
        }.value

        if let ctx = await metalTask {
            self.metalContext = ctx
            self.textureCache = TextureCache(device: ctx.device)
        } else {
            Self.logger.warning("MetalContext unavailable; falling back to CoreGraphics viewport.")
        }

        switch await catalogTask {
        case let .success(opened):
            self.catalog = opened
        case let .failure(err):
            Self.logger.error("SidecarCatalog failed to open: \(err.localizedDescription)")
            self.errorMessage = "Catalog unavailable (picks won't persist across restarts): \(err.localizedDescription)"
        }

        self.photosAccess = photosService.currentAccessState()
        if photosAccess.canRead {
            await refreshPhotosAlbums()
            // Auto-open the user's RAW album (or Recents) silently on cold launch when Photos is already authorized.
            if activeSource == nil,
               let preferred = photosAlbums.first(where: { $0.title == "RAW" }) ?? photosAlbums.first {
                openPhotosAlbum(preferred)
            }
        }
    }

    // MARK: - Window-Level Non-Text Keyboard Triage Monitor

    /// Installs a window-level key-down monitor so single-key culling shortcuts work reliably
    /// regardless of whether the user last clicked the sidebar, filmstrip, or canvas.
    private func installWindowKeyMonitorIfNeeded() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.handleKeyDownEvent(event) ? nil : event
        }
    }

    private func handleKeyDownEvent(_ event: NSEvent) -> Bool {
        // Ignore shortcuts with Command, Control, or Option modifiers (handled by Menu Bar).
        let disallowed: NSEvent.ModifierFlags = [.command, .control, .option]
        guard event.modifierFlags.intersection(disallowed).isEmpty else { return false }

        // Yield whenever a text field, search field, or sheet/panel text editor is first responder.
        if let window = event.window {
            if window.attachedSheet != nil { return false }
            if let responder = window.firstResponder,
               responder is NSText || responder is NSTextView {
                return false
            }
        }

        guard !assets.isEmpty else { return false }

        switch event.keyCode {
        case 123: // Left Arrow
            selectAdjacentAsset(offset: -1)
            return true
        case 124: // Right Arrow
            selectAdjacentAsset(offset: 1)
            return true
        case 126: // Up Arrow
            selectAdjacentGroup(offset: -1)
            return true
        case 125: // Down Arrow
            selectAdjacentGroup(offset: 1)
            return true
        case 49:  // Space -> Fit <-> 1:1 Loupe (matches macOS Quick Look / Apple Photos instinct)
            toggleZoom100()
            return true
        default:
            break
        }

        guard let chars = event.charactersIgnoringModifiers?.lowercased(), let ch = chars.first else {
            return false
        }
        switch ch {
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
        default:
            return false
        }
    }

    // MARK: - Derived Window Chrome & Collections

    /// Active window title matching Apple Photos / Pixelmator Pro (`"Kestrel"` when no source is open).
    public var windowTitle: String {
        activeSource?.displayTitle ?? "Kestrel"
    }

    /// Calm human-readable window subtitle (`"18 Picked · 412 Photos · 68 Groups"`, or empty when idle).
    public var windowSubtitle: String {
        if isLoadingSource {
            return "Scanning photos…"
        }
        guard !assets.isEmpty else { return "" }
        let pickedCount = assets.reduce(into: 0) { count, item in
            if item.pickState == .picked { count += 1 }
        }
        var parts: [String] = []
        if pickedCount > 0 {
            parts.append("\(pickedCount) Picked")
        }
        parts.append("\(assets.count) \(assets.count == 1 ? "Photo" : "Photos")")
        if groups.count > 1 {
            parts.append("\(groups.count) Groups")
        }
        return parts.joined(separator: " · ")
    }

    /// Indicates whether the active shoot mixes RAW and standard non-RAW images (controls filmstrip `RAW` badge).
    public var hasMixedFormats: Bool {
        var sawRAW = false
        var sawStandard = false
        for item in assets {
            if item.metadata.isRAW { sawRAW = true } else { sawStandard = true }
            if sawRAW && sawStandard { return true }
        }
        return false
    }

    /// Groups matching the currently active toolbar `groupFilter`.
    public var filteredGroups: [PhotoGroup] {
        switch groupFilter {
        case .all:
            return groups
        case .bursts:
            return groups.filter { $0.kind == .burst }
        case .singles:
            return groups.filter { $0.kind == .single }
        case .picked:
            let pickedSet = Set(assets.filter { $0.pickState == .picked }.map(\.id))
            return groups.filter { $0.assetIDs.contains(where: { pickedSet.contains($0) }) }
        }
    }

    /// Currently focused `PhotoAsset` in the viewport and inspector.
    public var selectedAsset: PhotoAsset? {
        guard let id = selectedAssetID else { return nil }
        return assets.first { $0.id == id }
    }

    /// Currently selected `PhotoGroup` in the sidebar.
    public var selectedGroup: PhotoGroup? {
        guard let id = selectedGroupID else { return nil }
        return groups.first { $0.id == id }
    }

    /// Ordered assets shown in the bottom filmstrip for the active group.
    public var displayedFilmstripAssets: [PhotoAsset] {
        if let group = selectedGroup {
            let lookup = Dictionary(uniqueKeysWithValues: assets.map { ($0.id, $0) })
            return group.assetIDs.compactMap { lookup[$0] }
        }
        return assets
    }

    /// Looks up a `PhotoAsset` by ID for sidebar group keyframe thumbnails.
    ///
    /// Args:
    ///   id: Optional asset identifier.
    ///
    /// Returns:
    ///   Matching `PhotoAsset`, or `nil` if not found.
    public func asset(forID id: String?) -> PhotoAsset? {
        guard let id else { return nil }
        return assets.first { $0.id == id }
    }

    /// Displays a whisper-quiet Pixelmator-style floating pill at the bottom of the canvas for 0.85s.
    ///
    /// Args:
    ///   message: Concise feedback label (e.g., `"Picked"`, `"Rejected"`, `"Focus Peaking On"`).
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

    /// Dismisses the active error banner message.
    public func dismissError() {
        errorMessage = nil
    }

    /// Opens macOS System Settings directly to Privacy & Security → Photos when authorization was denied.
    public func openSystemPhotosPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Photos") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Apple Photos Integration

    /// Requests PhotoKit authorization and populates the sidebar album list non-blockingly.
    public func connectPhotosLibrary() async {
        let state = await photosService.requestAccess()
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

    /// Asynchronously reloads Apple Photos Smart Albums and user albums off `@MainActor`.
    public func refreshPhotosAlbums() async {
        isRefreshingAlbums = true
        defer { isRefreshingAlbums = false }
        do {
            photosAlbums = try await photosService.fetchAlbums()
        } catch is CancellationError {
            return
        } catch {
            Self.logger.error("Failed to fetch Photos albums: \(error.localizedDescription)")
            errorMessage = error.localizedDescription
        }
    }

    /// Cancels any prior source scan and loads an Apple Photos album asynchronously with generation protection.
    ///
    /// Args:
    ///   album: Target `PhotosAlbum` selected in the sidebar.
    public func openPhotosAlbum(_ album: PhotosAlbum) {
        sourceGeneration &+= 1
        let gen = sourceGeneration
        sourceLoadTask?.cancel()
        burstScoringTask?.cancel()

        activeSource = .photosAlbum(album)
        isFoldersSectionExpanded = false
        isLoadingSource = true
        errorMessage = nil
        clearCurrentImages()

        let service = photosService
        sourceLoadTask = Task {
            do {
                var loaded = try await service.fetchAssets(inAlbumID: album.id, limit: 1_000)
                guard gen == self.sourceGeneration, !Task.isCancelled else { return }
                loaded = await self.mergeCatalogState(into: loaded)
                guard gen == self.sourceGeneration, !Task.isCancelled else { return }
                self.applyLoadedAssets(loaded, generation: gen)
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

    // MARK: - Local Folder Staging

    /// Presents a native macOS `NSOpenPanel` for selecting a local shoot directory or SD card.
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

    /// Cancels any prior source scan and recursively indexes a local folder asynchronously.
    ///
    /// Args:
    ///   url: Local directory URL to scan.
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

        let scanner = folderScanner
        sourceLoadTask = Task {
            do {
                var loaded = try await scanner.scan(folderURL: url)
                guard gen == self.sourceGeneration, !Task.isCancelled else { return }
                loaded = await self.mergeCatalogState(into: loaded)
                guard gen == self.sourceGeneration, !Task.isCancelled else { return }
                self.applyLoadedAssets(loaded, generation: gen)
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

    /// Selects a photo group in the sidebar and focuses its primary (recommended or first) frame.
    ///
    /// Args:
    ///   group: `PhotoGroup` to inspect, or `nil` to clear group selection.
    public func selectGroup(_ group: PhotoGroup?) {
        selectedGroupID = group?.id
        if let targetID = group?.primaryAssetID {
            selectAsset(id: targetID, forceReload: false)
        }
    }

    /// Steps backward or forward between groups in `filteredGroups` (`↑` / `↓`).
    ///
    /// Args:
    ///   offset: Signed group delta (`-1` for previous group, `+1` for next group).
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

    /// Selects a specific photo asset, immediately clearing any stale GPU texture from the previous photo.
    ///
    /// Synchronizes `selectedGroupID` if `id` belongs to a different group and prevents C-1 wrong-photo display.
    ///
    /// Args:
    ///   id: `PhotoAsset.id` to display.
    ///   forceReload: If `true`, reloads even if `selectedAssetID` already equals `id`.
    public func selectAsset(id: String, forceReload: Bool = false) {
        guard forceReload || selectedAssetID != id else { return }
        selectedAssetID = id
        if let owningGroup = groups.first(where: { $0.assetIDs.contains(id) }),
           selectedGroupID != owningGroup.id {
            selectedGroupID = owningGroup.id
        }
        resetViewportTransform()

        // Immediately clear any prior asset's GPU texture so Photo A never appears under Photo B's selection.
        if activeTextureAssetID != id {
            activeTexture = nil
            activeTextureAssetID = nil
            activeTextureIsFullSensor = false
        }
        activeFallbackImage = thumbnails[id]
        downloadProgress = nil
        errorMessage = nil

        loadFullResolution(for: id, fullSensorResolution: false)
    }

    /// Steps forward or backward frame-by-frame, crossing smoothly into the next or previous group at boundaries.
    ///
    /// Args:
    ///   offset: Signed step (`-1` for previous frame, `+1` for next frame).
    public func selectAdjacentAsset(offset: Int) {
        let visibleGroups = filteredGroups
        let flatAssetIDs: [String]
        if !visibleGroups.isEmpty {
            flatAssetIDs = visibleGroups.flatMap(\.assetIDs)
        } else {
            flatAssetIDs = assets.map(\.id)
        }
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

    /// Flags the currently selected photo as Picked, Rejected, or Undecided and persists to SQLite.
    ///
    /// Surfaces any SQLite write error to `errorMessage` and shows a subtle transient canvas HUD confirmation.
    ///
    /// Args:
    ///   state: Target `PickState` to assign.
    ///   advance: If `true`, automatically advances to the next photo across the shoot.
    public func setPickState(_ state: PickState, advance: Bool = false) {
        guard let id = selectedAssetID,
              let idx = assets.firstIndex(where: { $0.id == id }) else { return }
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

        if advance {
            selectAdjacentAsset(offset: 1)
        }
    }

    /// Resets pan and zoom back to aspect-fit (`1.0×`) without altering exposure EV preview.
    public func resetViewportTransform() {
        zoomScale = 1.0
        panOffset = .zero
    }

    /// Computes aspect-fit NDC scale factors `(fitX, fitY)` for the currently displayed image and drawable size.
    ///
    /// Returns:
    ///   Normalized device coordinate scale vector for `1.0×` fit-to-view.
    public func currentAspectFitScale() -> SIMD2<Float> {
        let viewW = max(Float(viewportDrawableSize.width), 1)
        let viewH = max(Float(viewportDrawableSize.height), 1)
        let viewAspect = viewW / viewH

        let imgW: Float
        let imgH: Float
        if let tex = activeTexture {
            imgW = Float(max(tex.width, 1))
            imgH = Float(max(tex.height, 1))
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

    /// Computes the exact `zoomScale` multiplier required for true 1:1 native pixel-to-drawable-pixel display.
    ///
    /// Returns:
    ///   Zoom multiplier (`>= 1.5`) representing true 100% 1:1 sensor pixel magnification.
    public func true100PercentZoomScale() -> Float {
        let fit = currentAspectFitScale()
        let drawW = max(Float(viewportDrawableSize.width), 1)
        let nativeW: Float
        if let mw = selectedAsset?.metadata.pixelWidth, mw > 0 {
            nativeW = Float(mw)
        } else if let tex = activeTexture {
            nativeW = Float(tex.width)
        } else {
            return 2.0
        }
        let fittedPixelW = max(1.0, drawW * fit.x)
        return max(1.5, min(16.0, nativeW / fittedPixelW))
    }

    /// Human-readable native pixel magnification percentage (e.g., `"100%"`) when zoomed in.
    public var formattedZoomPercentage: String {
        let oneToOne = max(0.01, true100PercentZoomScale())
        let pct = Int(((zoomScale / oneToOne) * 100.0).rounded())
        return "\(max(10, pct))%"
    }

    /// Toggles between `Fit` (`1.0×`) and true `1:1` (`100%` sensor pixel) zoom, upgrading to full sensor RAW if needed.
    public func toggleZoom100() {
        if zoomScale > 1.05 {
            resetViewportTransform()
        } else {
            zoomScale = true100PercentZoomScale()
            panOffset = .zero
            upgradeToFullSensorIfNeeded()
        }
    }

    /// Requests an unscaled full-sensor 16-bit RAW decode when zoomed past the 4096 px working-set cap.
    public func upgradeToFullSensorIfNeeded() {
        guard let id = selectedAssetID,
              !activeTextureIsFullSensor,
              let asset = selectedAsset else { return }
        let maxMetaSide = max(asset.metadata.pixelWidth ?? 0, asset.metadata.pixelHeight ?? 0)
        if maxMetaSide > 4096 || activeTexture.map({ max($0.width, $0.height) >= 4096 }) == true {
            loadFullResolution(for: id, fullSensorResolution: true)
        }
    }

    // MARK: - Bounded Filmstrip & Sidebar Keyframe Thumbnail Pipeline

    /// Enqueues a bounded, LRU-managed Tier 1 thumbnail load if not already cached.
    ///
    /// Args:
    ///   asset: `PhotoAsset` appearing in the sidebar group list or filmstrip.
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

            let decoder = rawDecoder
            let service = photosService
            thumbnailTasks[asset.id] = Task {
                defer {
                    self.thumbnailTasks[asset.id] = nil
                    self.pumpThumbnailQueue()
                }
                do {
                    let thumb: CGImage
                    switch asset.origin {
                    case let .localFile(url):
                        thumb = try await decoder.decodePreview(from: url, maxPixelSize: 320)
                    case let .photoLibrary(localID):
                        thumb = try await service.loadThumbnail(
                            localIdentifier: localID,
                            targetSize: CGSize(width: 320, height: 320),
                            fastFormat: false
                        )
                    }
                    guard !Task.isCancelled else { return }
                    self.storeThumbnail(thumb, for: asset.id)
                    if self.selectedAssetID == asset.id && self.activeFallbackImage == nil {
                        self.activeFallbackImage = thumb
                    }
                } catch {
                    // Non-fatal in thumbnail lists; full decode surfaces errors when selected.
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

    // MARK: - Progressive Two-Stage GPU Decode Pipeline

    private func loadFullResolution(for assetID: String, fullSensorResolution: Bool) {
        decodeTask?.cancel()
        guard let asset = assets.first(where: { $0.id == assetID }) else { return }

        let cacheKey = fullSensorResolution ? "\(assetID)#full" : "\(assetID)#4k"
        let maxDim: Int? = fullSensorResolution ? nil : 4096

        if metalContext != nil, let cached = textureCache.texture(for: cacheKey) {
            activeTexture = cached.texture
            activeTextureAssetID = assetID
            activeTextureIsFullSensor = fullSensorResolution
            isDecodingFullImage = false
            return
        }

        isDecodingFullImage = true
        let decoder = rawDecoder
        let service = photosService
        let cache = textureCache
        let context = metalContext

        decodeTask = Task {
            do {
                // Stage 1 (< 15 ms): Display fast preview immediately so the viewport never lags behind selection.
                if self.activeTextureAssetID != assetID {
                    if let existingThumb = self.thumbnails[assetID] {
                        self.activeFallbackImage = existingThumb
                        if let context,
                           let previewTex = try? await decoder.upload(cgImage: existingThumb, metalContext: context),
                           !Task.isCancelled, self.selectedAssetID == assetID, self.activeTextureAssetID != assetID {
                            self.activeTexture = previewTex.texture
                            self.activeTextureAssetID = assetID
                            self.activeTextureIsFullSensor = false
                        }
                    } else if case let .photoLibrary(localID) = asset.origin {
                        if let fastThumb = try? await service.loadThumbnail(
                            localIdentifier: localID,
                            targetSize: CGSize(width: 640, height: 640),
                            fastFormat: true
                        ), !Task.isCancelled, self.selectedAssetID == assetID {
                            self.activeFallbackImage = fastThumb
                            if let context, self.activeTextureAssetID != assetID,
                               let previewTex = try? await decoder.upload(cgImage: fastThumb, metalContext: context),
                               !Task.isCancelled, self.selectedAssetID == assetID {
                                self.activeTexture = previewTex.texture
                                self.activeTextureAssetID = assetID
                                self.activeTextureIsFullSensor = false
                            }
                        }
                    }
                }

                try Task.checkCancellation()

                // Stage 2: Silent Tier 2 16-bit GPU RAW upgrade (no flashing telemetry badge unless downloading over iCloud).
                switch asset.origin {
                case let .localFile(url):
                    if let context {
                        let tex = try await decoder.decodeGPU(from: url, maxDimension: maxDim, metalContext: context)
                        try Task.checkCancellation()
                        cache.insert(tex, for: cacheKey)
                        guard self.selectedAssetID == assetID else { return }
                        self.activeTexture = tex.texture
                        self.activeTextureAssetID = assetID
                        self.activeTextureIsFullSensor = fullSensorResolution
                    } else {
                        let preview = try await decoder.decodePreview(from: url, maxPixelSize: maxDim ?? 4096)
                        try Task.checkCancellation()
                        guard self.selectedAssetID == assetID else { return }
                        self.activeFallbackImage = preview
                    }

                case let .photoLibrary(localID):
                    let payload = try await service.loadOriginalPayload(localIdentifier: localID) { progress in
                        Task { @MainActor in
                            if self.selectedAssetID == assetID {
                                self.downloadProgress = progress < 0.99 ? progress : nil
                            }
                        }
                    }

                    defer {
                        if case let .rawFile(tempURL, _, _, _) = payload {
                            try? FileManager.default.removeItem(at: tempURL)
                        }
                    }

                    try Task.checkCancellation()
                    if self.selectedAssetID == assetID,
                       let idx = self.assets.firstIndex(where: { $0.id == assetID }) {
                        self.assets[idx].metadata = payload.metadata
                        self.assets[idx].filename = payload.filename
                    }

                    if let context {
                        let tex: SendableTexture
                        switch payload {
                        case let .rawFile(tempURL, _, _, _):
                            tex = try await decoder.decodeGPU(from: tempURL, maxDimension: maxDim, metalContext: context)
                        case let .imageData(data, _, isRAW, uti, orientation, _):
                            tex = try await decoder.decodeGPU(
                                from: data,
                                isRAW: isRAW,
                                identifierHint: uti,
                                orientation: orientation,
                                maxDimension: maxDim,
                                metalContext: context
                            )
                        }
                        try Task.checkCancellation()
                        cache.insert(tex, for: cacheKey)
                        guard self.selectedAssetID == assetID else { return }
                        self.activeTexture = tex.texture
                        self.activeTextureAssetID = assetID
                        self.activeTextureIsFullSensor = fullSensorResolution
                    } else {
                        let preview: CGImage
                        switch payload {
                        case let .rawFile(tempURL, _, _, _):
                            preview = try await decoder.decodePreview(from: tempURL, maxPixelSize: maxDim ?? 4096)
                        case let .imageData(data, _, _, _, _, _):
                            preview = try await decoder.decodePreview(from: data, maxPixelSize: maxDim ?? 4096)
                        }
                        guard self.selectedAssetID == assetID else { return }
                        self.activeFallbackImage = preview
                    }
                }

                if self.selectedAssetID == assetID {
                    self.downloadProgress = nil
                    self.isDecodingFullImage = false
                }
            } catch is CancellationError {
                return
            } catch {
                guard self.selectedAssetID == assetID else { return }
                if self.activeTextureAssetID != assetID {
                    self.activeTexture = nil
                }
                self.downloadProgress = nil
                self.isDecodingFullImage = false
                self.errorMessage = error.localizedDescription
                Self.logger.error("Full-res decode failed for \(assetID): \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Background Burst Subject-Sharpness Ranking

    private func applyLoadedAssets(_ loaded: [PhotoAsset], generation: UInt64) {
        self.assets = loaded
        let grouper = TemporalGrouper(maxBurstGapSeconds: burstMaxGapSeconds)
        self.groups = grouper.group(assets: loaded)

        if let firstGroup = groups.first {
            selectedGroupID = firstGroup.id
            if let firstAsset = firstGroup.primaryAssetID {
                selectAsset(id: firstAsset)
            }
        }

        startBackgroundBurstRanking(generation: generation)
    }

    private func startBackgroundBurstRanking(generation: UInt64) {
        burstScoringTask?.cancel()
        let burstAssetIDs = Set(groups.filter { $0.kind == .burst }.flatMap(\.assetIDs))
        let unscored = assets.filter { burstAssetIDs.contains($0.id) && $0.sharpnessScore == nil }
        guard !unscored.isEmpty else { return }

        isRankingBursts = true
        let decoder = rawDecoder
        let service = photosService
        let analyzer = visionAnalyzer
        let activeCatalog = catalog

        burstScoringTask = Task.detached(priority: .utility) { [weak self] in
            var computedScores: [String: Double] = [:]
            for asset in unscored {
                if Task.isCancelled { return }
                do {
                    let preview: CGImage
                    switch asset.origin {
                    case let .localFile(url):
                        preview = try await decoder.decodePreview(from: url, maxPixelSize: 512)
                    case let .photoLibrary(localID):
                        preview = try await service.loadThumbnail(
                            localIdentifier: localID,
                            targetSize: CGSize(width: 512, height: 512),
                            fastFormat: false
                        )
                    }
                    if Task.isCancelled { return }
                    let score = analyzer.scoreSubjectSharpness(of: preview)
                    computedScores[asset.id] = score
                    try? await activeCatalog?.saveState(
                        assetID: asset.id,
                        pickState: asset.pickState,
                        sharpnessScore: score,
                        speciesLabel: asset.speciesLabel
                    )
                } catch {
                    continue
                }
            }

            let finalScores = computedScores
            await MainActor.run {
                guard let self, self.sourceGeneration == generation, !Task.isCancelled else { return }
                for idx in self.assets.indices {
                    if let s = finalScores[self.assets[idx].id] {
                        self.assets[idx].sharpnessScore = s
                    }
                }
                let assetLookup = Dictionary(uniqueKeysWithValues: self.assets.map { ($0.id, $0) })
                for gIdx in self.groups.indices where self.groups[gIdx].kind == .burst {
                    let members = self.groups[gIdx].assetIDs.compactMap { assetLookup[$0] }
                    let scored = members.filter { $0.sharpnessScore != nil }
                    self.groups[gIdx].recommendedAssetID = scored.max {
                        ($0.sharpnessScore ?? 0) < ($1.sharpnessScore ?? 0)
                    }?.id
                }
                self.isRankingBursts = false
            }
        }
    }

    private func mergeCatalogState(into loaded: [PhotoAsset]) async -> [PhotoAsset] {
        guard let catalog, !loaded.isEmpty else { return loaded }
        do {
            let ids = loaded.map(\.id)
            let saved = try await catalog.loadStates(for: ids)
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
        decodeTask?.cancel()
        burstScoringTask?.cancel()
        thumbnailTasks.values.forEach { $0.cancel() }
        thumbnailTasks.removeAll()
        pendingThumbnailQueue.removeAll()
        thumbnails.removeAll()
        thumbnailLRUOrder.removeAll()
        activeTexture = nil
        activeTextureAssetID = nil
        activeTextureIsFullSensor = false
        activeFallbackImage = nil
        downloadProgress = nil
        isRankingBursts = false
        selectedGroupID = nil
        selectedAssetID = nil
    }
}
