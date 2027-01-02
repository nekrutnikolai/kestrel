import AppKit
import CoreGraphics
import Foundation
import KestrelCore
import SwiftUI
import UniformTypeIdentifiers
import os
import simd

/// Quiet completion banner payload surfaced for 4.5 seconds when a background Focus Stack or
/// Panorama job finishes while the user is browsing another photo, Gallery, or Insights.
public struct CompletedMergeBanner: Equatable, Sendable {
    public let id: UUID
    public let groupID: String
    public let primaryAssetID: String?
    public let message: String

    /// Creates a completed background-merge banner record.
    public init(id: UUID = UUID(), groupID: String, primaryAssetID: String?, message: String) {
        self.id = id
        self.groupID = groupID
        self.primaryAssetID = primaryAssetID
        self.message = message
    }
}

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
    case bursts = "Bursts"
    case focusStacks = "Focus Stacks"
    case panoramas = "Panoramas"
    case singles = "Singles"

    public var id: String { rawValue }

    /// SF Symbol representing this smart group filter.
    public var systemImage: String {
        switch self {
        case .all: return "square.grid.2x2"
        case .favorites: return "heart"
        case .bursts: return "square.stack.3d.down.right"
        case .focusStacks: return "camera.metering.multispot"
        case .panoramas: return "pano"
        case .singles: return "photo"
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
    private nonisolated static let logger = Logger(subsystem: "com.nekrutnikolai.kestrel", category: "AppState")

    // MARK: - Workspace Mode & Source State

    public var workspaceMode: WorkspaceMode = .loupe {
        didSet {
            guard workspaceMode != oldValue else { return }
            if workspaceMode != .loupe {
                cancelDecodeTask()
                cancelFullSensorUpgradeTask()
                downloadProgress = nil
                activeFrame = nil
                activeFrameAssetID = nil
                activeFallbackImage = nil
                services.imageRenderer.trimCaches(targetBytes: 128 * 1_048_576)

                if workspaceMode == .gallery {
                    if showInspector {
                        showInspector = false
                    }
                    if isSubjectHighlightActive {
                        isSubjectHighlightActive = false
                    }
                    if isCompareModeActive {
                        isCompareModeActive = false
                    }
                    if let id = selectedAssetID {
                        updateNeighborPrefetch(around: id, isRapidScrub: false)
                    }
                }
            } else {
                releaseTextFocusForCanvasNavigation()
                loadSelectedAssetFrame()
            }
        }
    }
    public var isBootstrapped: Bool = false
    public var isRefreshingAlbums: Bool = false
    public var photosAccess: LibraryAccessState = .notDetermined
    /// Current macOS Photos authorization state, synchronized with `photosAccess`.
    public var photosAccessState: LibraryAccessState {
        get { photosAccess }
        set { photosAccess = newValue }
    }
    /// Whether the user has dismissed the subtle top-of-workspace Limited Photos access banner.
    public var isLimitedAccessBannerDismissed: Bool = false
    /// Whether the active source is an Apple Photos album (as opposed to a local folder or empty state).
    public var isShowingPhotosSource: Bool {
        if case .photosAlbum = activeSource { return true }
        return false
    }
    /// Whether a local filesystem folder or SD card is currently open as the active source.
    public var isShowingLocalFolder: Bool {
        if case .localFolder = activeSource { return true }
        return false
    }
    public var photosAlbums: [LibraryAlbum] = []
    public var recentFolders: [URL] = []
    public var activeSource: SidebarSource?
    public var isPhotosSectionExpanded: Bool = true
    public var isFoldersSectionExpanded: Bool = true
    public var isDropTargeted: Bool = false

    // MARK: - Asset, Group & Insights Filter State

    public var assets: [PhotoAsset] = [] {
        didSet {
            if !isInPlaceAssetPropertyMutation {
                rebuildAssetIndexes()
            }
        }
    }
    public var groups: [PhotoGroup] = [] {
        didSet {
            if !isSystemGroupUpdate && !oldValue.isEmpty && !groups.isEmpty {
                recordExternalGroupDiffIfNeeded(oldGroups: oldValue, newGroups: groups)
            }
            rebuildGroupIndexes()
        }
    }
    public var groupFilter: GroupFilter = .all {
        didSet {
            if groupFilter != oldValue {
                invalidateFilterAndNavigationCaches()
            }
        }
    }
    public var searchQuery: String = "" {
        didSet {
            if searchQuery != oldValue {
                invalidateFilterAndNavigationCaches()
            }
        }
    }
    public var isSearchFieldFocused: Bool = false
    public var searchFocusTrigger: UInt64 = 0
    public var insightsDrilldownFilter: InsightsDrilldownFilter? {
        didSet {
            if insightsDrilldownFilter != oldValue {
                invalidateFilterAndNavigationCaches()
            }
        }
    }
    public var speciesFilterLabel: String? {
        didSet {
            if speciesFilterLabel != oldValue {
                invalidateFilterAndNavigationCaches()
            }
        }
    }
    public var speciesFamilyFilterLabel: String? {
        didSet {
            if speciesFamilyFilterLabel != oldValue {
                invalidateFilterAndNavigationCaches()
            }
        }
    }
    public var selectedGroupID: String? {
        didSet {
            if !isUpdatingMultiSelectionInternally && selectedGroupID == nil {
                selectedGroupIDs.removeAll()
                groupSelectionAnchorID = nil
            }
            guard selectedGroupID != oldValue else { return }
            if oldValue != nil {
                if isCompareModeActive {
                    isCompareModeActive = false
                } else if let pinned = compareCandidateAssetID,
                          group(forID: selectedGroupID)?.assetIDs.contains(pinned) != true {
                    compareCandidateAssetID = nil
                }
            }
        }
    }
    public var selectedAssetID: String?
    /// Currently multi-selected `PhotoGroup.id` values in `Gallery` mode.
    public var selectedGroupIDs: Set<String> = []
    /// Anchor `PhotoGroup.id` for `⇧-Click` and `⇧-Arrow` contiguous range selection in `Gallery`.
    public var groupSelectionAnchorID: String?
    /// Currently multi-selected `PhotoAsset.id` values in `Loupe` / `FilmstripView`.
    public var selectedAssetIDs: Set<String> = []
    /// Anchor `PhotoAsset.id` for `⇧-Click` and `⇧-Arrow` contiguous range selection in `Loupe`.
    public var assetSelectionAnchorID: String?
    @ObservationIgnored private var isUpdatingMultiSelectionInternally: Bool = false

    // MARK: - Workflow & Compute Results State (Used by Wave 1 UI Agents)

    public var isCompareModeActive: Bool = false {
        didSet {
            guard isCompareModeActive != oldValue else { return }
            if !isCompareModeActive {
                compareCandidateAssetID = nil
                LoupeCompareController.shared(for: self).teardown()
            } else if isSubjectHighlightActive {
                isSubjectHighlightActive = false
            }
        }
    }
    public var compareCandidateAssetID: String?
    /// Total count of user-logged classification feedback entries persisted in `SidecarCatalog`.
    public var savedFeedbackCount: Int = 0
    public var focusStackResults: [String: FocusStackResult] = [:] {
        didSet {
            guard !isPruningBoundedResultCache else { return }
            syncAndBoundCombinedMergedMasterCaches()
        }
    }
    public var excludedFocusSliceIDs: [String: Set<String>] = [:]
    public var panoramaResults: [String: PanoramaResult] = [:] {
        didSet {
            guard !isPruningBoundedResultCache else { return }
            syncAndBoundCombinedMergedMasterCaches()
        }
    }
    /// Group IDs whose newly merged Focus Stack or Panorama master is still awaiting completion
    /// of its automatic `"Kestrel Masters"` save and must never be compacted or evicted prematurely.
    public var unsavedMergedGroupIDs: Set<String> = []
    /// Returned Apple Photos identifier (or saved file identifier) for each group's persisted
    /// `"Kestrel Masters"` output, keyed by `PhotoGroup.id`.
    public var savedMasterIdentifierByGroupID: [String: String] = [:]
    /// Persisted diagnostic and deep-zoom merged master records indexed by exported asset ID.
    public var linkedMergedMastersByExportedAssetID: [String: MergedMasterRecord] = [:]
    /// Persisted diagnostic and deep-zoom merged master records indexed by originating `PhotoGroup.id`.
    public var linkedMergedMastersByGroupID: [String: MergedMasterRecord] = [:]
    /// Root directory backing disk-persisted panorama/focus-stack previews, diagnostics, and deep-zoom tiles.
    public var artifactRootDirectory: URL = MergedMasterArtifactStore.defaultRootDirectory()
    @ObservationIgnored private var inFlightPyramidAssetIDs: Set<String> = []
    @ObservationIgnored private var mergedArtifactImageCache: [String: CGImage] = [:]
    @ObservationIgnored private var mergedArtifactImageLRU: [String] = []
    @ObservationIgnored private var tilePyramidManifestCache: [String: PanoramaTilePyramidManifest] = [:]
    @ObservationIgnored private var tilePyramidManifestLRU: [String] = []
    private let maxCachedMergedArtifactImages = 12
    private let maxCachedTilePyramidManifests = 24
    public var speciesPredictions: [String: SpeciesPrediction] = [:] {
        didSet {
            guard !isBatchMutatingSpeciesPredictions else { return }
            if speciesPredictions.isEmpty {
                speciesPredictionLRUOrder.removeAll()
            } else if speciesPredictions.count > maxCachedSpeciesPredictions {
                isBatchMutatingSpeciesPredictions = true
                defer { isBatchMutatingSpeciesPredictions = false }
                speciesPredictionLRUOrder.removeAll { speciesPredictions[$0] == nil }
                let tracked = Set(speciesPredictionLRUOrder)
                for key in speciesPredictions.keys where !tracked.contains(key) {
                    speciesPredictionLRUOrder.append(key)
                }
                while speciesPredictions.count > maxCachedSpeciesPredictions, !speciesPredictionLRUOrder.isEmpty {
                    let evicted = speciesPredictionLRUOrder.removeFirst()
                    speciesPredictions.removeValue(forKey: evicted)
                }
            }
            invalidateFilterAndNavigationCaches()
        }
    }
    public var modelPackStatus: ModelPackStatus = .notInstalled
    public var isScanningWildlife: Bool = false
    public var wildlifeScanCompletedCount: Int = 0
    public var wildlifeScanTotalCount: Int = 0
    public var wildlifeScanEstimatedSecondsRemaining: Double?
    public var wildlifeScanSightingsFoundCount: Int = 0
    public var showWildlifeProgressPopover: Bool = false {
        didSet {
            refreshModalPopoverState()
        }
    }

    /// Fraction (`0.0 ... 1.0`) of groups analyzed in the active wildlife identification run.
    public var wildlifeScanProgressFraction: Double {
        guard wildlifeScanTotalCount > 0 else { return 0.0 }
        return min(1.0, max(0.0, Double(wildlifeScanCompletedCount) / Double(wildlifeScanTotalCount)))
    }

    /// Human-readable rolling time estimate for the active wildlife scan (e.g., `"~35s left"`).
    public var formattedWildlifeScanETA: String? {
        guard wildlifeScanCompletedCount > 0,
              let remaining = wildlifeScanEstimatedSecondsRemaining,
              remaining.isFinite else {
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

    // MARK: - Progressive Image & Opaque Frame State

    public var thumbnails: [String: CGImage] = [:]
    public var activeFrame: RenderedFrame?
    public var activeFrameAssetID: String?
    public var activeFallbackImage: CGImage?

    // MARK: - Calm Progress, HUD & Diagnostics State

    public var isLoadingSource: Bool = false
    public var isIndexingOpticalMetadata: Bool = false
    public var opticalMetadataIndexedCount: Int = 0
    public var opticalMetadataTotalCount: Int = 0
    public var downloadProgress: Double?
    public var transientHUDMessage: String?
    public var completedMergeBanner: CompletedMergeBanner?
    public var errorMessage: String? {
        didSet {
            if errorMessage == nil {
                isErrorMessagePersistent = false
            }
        }
    }

    // MARK: - Viewport & Inspector State (Canvas-First: Inspector Hidden on Cold Launch)

    public var showInspector: Bool = false
    /// Whether the Loupe animal subject bounding-box and species callout overlay is currently active.
    public var isSubjectHighlightActive: Bool = false
    /// Direct `@Observable` bounding box for the currently selected Loupe photo when available.
    public var activeSubjectBoundingBox: NormalizedBoundingBox?
    /// Whether an on-demand subject bounding-box detection pass is currently running for the active Loupe photo.
    public var isDetectingSubjectBox: Bool = false
    /// Controls whether local filesystem deletions present a native macOS confirmation dialog.
    ///
    /// Defaults to `true` in production; headless verification tests may set this to `false`.
    public var confirmLocalTrashWithDialog: Bool = true
    public var showExportPopover: Bool = false {
        didSet {
            refreshModalPopoverState()
        }
    }
    public var showBackgroundMergesPopover: Bool = false {
        didSet {
            refreshModalPopoverState()
        }
    }
    /// Persisted Apple Photos deletions staged for single-batch confirmation in Recently Deleted.
    public var stagedPhotoDeletions: [StagedPhotoDeletionRecord] = []
    /// Total count of Apple Photos currently staged for single-batch deletion.
    public var stagedPhotoDeletionCount: Int { stagedPhotoDeletions.count }
    /// Whether a single-batch commit of staged Apple Photos deletions is currently in flight.
    public var isCommittingStagedDeletions: Bool = false
    /// Whether the Staged Trash review and single-batch commit popover is currently presented.
    public var showStagedTrashPopover: Bool = false {
        didSet {
            refreshModalPopoverState()
        }
    }
    /// Whether the modal Keyboard Shortcuts Cheat Sheet (`?` / `⌘/`) is currently presented.
    ///
    /// Follows Apple's Human Interface Guidelines
    /// (https://developer.apple.com/design/human-interface-guidelines/offering-help).
    public var showKeyboardShortcutsSheet: Bool = false {
        didSet {
            refreshModalPopoverState()
        }
    }
    /// Currently selected topic inside the native `Kestrel Help` reference window.
    public var activeHelpTopic: KestrelHelpTopic = .quickTriage
    /// Live search query filtering topics and cards inside `Kestrel Help`.
    public var helpSearchQuery: String = ""
    /// Whether the `Kestrel Help` utility window is currently open.
    public var isHelpWindowPresented: Bool = false
    /// Monotonic counter incremented each time `openHelp(topic:presentWindow:)` is invoked.
    public var helpWindowPresentationTrigger: Int = 0
    public var isAnyModalPopoverOpen: Bool = false

    func refreshModalPopoverState() {
        isAnyModalPopoverOpen = showExportPopover
            || showWildlifeProgressPopover
            || showBackgroundMergesPopover
            || showStagedTrashPopover
            || showKeyboardShortcutsSheet
            || InspectorSpeciesController.shared(for: self).isSpeciesPopoverPresented
    }

    /// Opens the native `Kestrel Help` reference window, optionally deep-linking to a specific topic.
    ///
    /// Follows Apple's Human Interface Guidelines
    /// (https://developer.apple.com/design/human-interface-guidelines/offering-help) by dismissing
    /// transient shortcut sheets before surfacing the searchable non-modal Help window.
    ///
    /// Args:
    ///   topic: Optional `KestrelHelpTopic` to select when presenting the Help window.
    ///   presentWindow: When `true`, brings the standalone `Kestrel Help` window to the front.
    public func openHelp(topic: KestrelHelpTopic? = nil, presentWindow: Bool = true) {
        if showKeyboardShortcutsSheet {
            showKeyboardShortcutsSheet = false
        }
        if let topic {
            activeHelpTopic = topic
        }
        isHelpWindowPresented = true
        helpWindowPresentationTrigger &+= 1
        if presentWindow {
            KestrelHelpWindowManager.shared.present(state: self)
        }
    }

    /// Closes the standalone `Kestrel Help` utility window and clears its presentation flag.
    ///
    /// Follows Apple's Human Interface Guidelines
    /// (https://developer.apple.com/design/human-interface-guidelines/offering-help).
    public func closeHelpWindow() {
        isHelpWindowPresented = false
        KestrelHelpWindowManager.shared.close()
    }

    /// Toggles the modal Keyboard Shortcuts Cheat Sheet (`?` / `⌘/`).
    ///
    /// Follows Apple's Human Interface Guidelines
    /// (https://developer.apple.com/design/human-interface-guidelines/offering-help).
    public func toggleKeyboardShortcutsSheet() {
        showKeyboardShortcutsSheet.toggle()
    }

    /// Purges transient decoded image caches and Metal GPU preview textures, then confirms with a HUD toast.
    ///
    /// Useful from `System & Memory Diagnostics` inside `Kestrel Help` per Apple's Human Interface
    /// Guidelines (https://developer.apple.com/design/human-interface-guidelines/offering-help).
    public func resetPreviewAndGPUCaches() {
        services.imageRenderer.clearCaches()
        services.photoSource.trimTransientCaches(keepFocusedOnly: false)
        clearMergedArtifactImageCache()
        tilePyramidManifestCache.removeAll()
        tilePyramidManifestLRU.removeAll()
        MergedMasterArtifactStore.clearTilePyramids()
        showTransientHUD("Preview & GPU Caches Cleared")
    }

    /// Requests keyboard focus in the top-toolbar `NSSearchField` (`⌘F`).
    public func focusSearchField() {
        searchFocusTrigger &+= 1
    }

    /// Releases keyboard focus from any active search field or text view so Loupe canvas
    /// arrow keys and single-key triage shortcuts respond immediately.
    public func releaseTextFocusForCanvasNavigation() {
        if isSearchFieldFocused {
            isSearchFieldFocused = false
        }
        for win in NSApplication.shared.windows
        where win.level == .normal
            && win.title != "Settings"
            && win.title != "Kestrel Help"
            && win.identifier?.rawValue != "kestrel-help" {
            if let responder = win.firstResponder,
               responder is NSText || responder is NSTextView {
                win.makeFirstResponder(nil)
            }
        }
    }
    public var galleryTileSize: Double = 210
    public var gallerySquareAspect: Bool = false
    /// Active chronological display order for the Gallery grid (`Oldest First` by default).
    ///
    /// Invalidates cached group lists and index maps when changed so Shift-click range selection,
    /// arrow-key navigation, and directional thumbnail prefetch automatically adapt per Apple's Human
    /// Interface Guidelines (https://developer.apple.com/design/human-interface-guidelines).
    public var gallerySortOrder: GallerySortOrder = .oldestFirst {
        didSet {
            guard gallerySortOrder != oldValue else { return }
            cachedFilteredGroups = nil
            cachedFilteredGroupIndexByID = nil
            cachedFlatAssetIDs = nil
            cachedFlatIndexByID = nil
            lastGalleryPrefetchAnchorIndex = -999
        }
    }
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
        static let stageApplePhotosDeletions = "kestrel.settings.stageApplePhotosDeletions"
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
    /// When `true`, deleting Apple Photos assets stages them instantly with zero macOS popups and full
    /// `⌘Z`/`⌃Z` Undo/Redo until the user commits the whole batch in one confirmation dialog.
    public var stageApplePhotosDeletions: Bool = true {
        didSet {
            UserDefaults.standard.set(stageApplePhotosDeletions, forKey: PreferenceKey.stageApplePhotosDeletions)
        }
    }

    // MARK: - Injected Decoupled Services

    public var services: KestrelServices
    public var viewportProvider: any ViewportSurfaceProvider
    public let undoManager = UndoManager()
    @ObservationIgnored private var catalog: SidecarCatalog?
    private let bootstrapFactory: (@Sendable () async -> (services: KestrelServices, viewport: any ViewportSurfaceProvider))?

    // MARK: - Concurrency, Key Monitor & Bounded LRU Tracking

    @ObservationIgnored private var assetIndexByID: [String: Int] = [:]
    @ObservationIgnored private var cachedAssetsByIDStorage: [String: PhotoAsset]?
    @ObservationIgnored private var groupIndexByID: [String: Int] = [:]
    @ObservationIgnored private var owningGroupIDByAssetID: [String: String] = [:]
    @ObservationIgnored private var userLockedGroupAssetIDs: Set<String> = []
    @ObservationIgnored private var isSystemGroupUpdate: Bool = false
    @ObservationIgnored private var isInPlaceAssetPropertyMutation: Bool = false
    @ObservationIgnored private var isPruningBoundedResultCache: Bool = false
    @ObservationIgnored private var isBatchMutatingSpeciesPredictions: Bool = false
    @ObservationIgnored private var pendingFeedbackTaskCount: Int = 0
    @ObservationIgnored private var lastNavigationOffset: Int = 1
    @ObservationIgnored private var cachedToolbarAndSpeciesGroups: [PhotoGroup]?
    @ObservationIgnored private var cachedFilteredGroups: [PhotoGroup]?
    @ObservationIgnored private var cachedFilteredGroupIndexByID: [String: Int]?
    @ObservationIgnored private var cachedFlatAssetIDs: [String]?
    @ObservationIgnored private var cachedFlatIndexByID: [String: Int]?
    @ObservationIgnored private var cachedGroupCountsByFilter: [GroupFilter: Int]?
    @ObservationIgnored private var cachedSuggestionChips: [SearchSuggestionChip]?
    @ObservationIgnored private var cachedSummaryCounts: (favorites: Int, hasMixedFormats: Bool)?
    @ObservationIgnored private var cachedUnscannedWildlifeGroupCount: Int?
    @ObservationIgnored private var cachedInsightsSnapshot: ShootInsightsSnapshot?
    @ObservationIgnored private var cachedDiscoveredSpeciesLabels: [String]?
    @ObservationIgnored private var cachedDiscoveredFamilyLabels: [String]?
    private enum MergedMasterCacheKind: Equatable {
        case focusStack
        case panorama
    }

    private struct MergedMasterCacheKey: Equatable {
        let kind: MergedMasterCacheKind
        let groupID: String
    }

    @ObservationIgnored private var mergedMasterLRUOrder: [MergedMasterCacheKey] = []
    @ObservationIgnored private var speciesPredictionLRUOrder: [String] = []
    @ObservationIgnored private var memoryWatchdog: UnifiedMemoryWatchdog?

    private let maxCachedMergedMasters = 16
    private let maxCachedSpeciesPredictions = 1_024

    @ObservationIgnored private(set) var sourceGeneration: UInt64 = 0
    @ObservationIgnored private var isErrorMessagePersistent: Bool = false
    @ObservationIgnored private var deletionSessionEpoch: Int = 0
    @ObservationIgnored private var inFlightDeletionAssetIDs: Set<String> = []
    @ObservationIgnored private var mergedMasterWriteTail: Task<Void, Never>?
    @ObservationIgnored private var favoriteWriteTailsByAssetID: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var favoriteWriteTokensByAssetID: [String: UUID] = [:]
    @ObservationIgnored private var speciesWarmupTask: Task<Void, Never>?
    @ObservationIgnored private var sourceLoadTask: Task<Void, Never>?
    @ObservationIgnored private var groupRefinementTask: Task<Void, Never>?
    @ObservationIgnored private var sceneTagIndexingTask: Task<Void, Never>?
    @ObservationIgnored private var opticalMetadataIndexingTask: Task<Void, Never>?
    @ObservationIgnored private var activeGroupScoringTask: Task<Void, Never>?
    @ObservationIgnored private var wildlifeScanTask: Task<Void, Never>?
    @ObservationIgnored private var wildlifeResetPersistenceTask: Task<Void, Never>?
    @ObservationIgnored private var activeWildlifeScanID: UUID?
    @ObservationIgnored private var activeWildlifeScanIsManual: Bool = false
    @ObservationIgnored private var subjectBoxDetectionTask: Task<Void, Never>?
    @ObservationIgnored private var activeSubjectBoxTaskID: UUID?
    @ObservationIgnored private var refinedSubjectBoxAssetIDs: Set<String> = []
    @ObservationIgnored private var stagedAssetSnapshotsByID: [String: PhotoAsset] = [:]
    @ObservationIgnored private var stagedAssetSourceAlbumIDByID: [String: String] = [:]
    @ObservationIgnored private var hasLoadedPersistedStagedDeletions: Bool = false
    @ObservationIgnored private var decodeTask: Task<Void, Never>?
    @ObservationIgnored private var decodeTaskAssetID: String?
    @ObservationIgnored private var decodeTaskIsFullSensor: Bool = false
    @ObservationIgnored private var activeDecodeToken: UUID?
    @ObservationIgnored private var fullSensorUpgradeTask: Task<Void, Never>?
    @ObservationIgnored private var fullSensorUpgradeAssetID: String?
    @ObservationIgnored private var activeUpgradeToken: UUID?
    @ObservationIgnored private var hudDismissTask: Task<Void, Never>?
    @ObservationIgnored private var mergeBannerDismissTask: Task<Void, Never>?
    @ObservationIgnored private var keyMonitor: Any?
    @ObservationIgnored private var thumbnailTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var thumbnailUpgradeTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var thumbnailLRUOrder: [String] = []
    @ObservationIgnored private var crispThumbnailAssetIDs: Set<String> = []
    @ObservationIgnored private var stagedCompletedThumbnails: [String: CGImage] = [:]
    @ObservationIgnored private var thumbnailFlushTask: Task<Void, Never>?
    @ObservationIgnored private var lastGalleryAppearedIndex: Int = 0
    @ObservationIgnored private var lastGalleryPrefetchAnchorIndex: Int = -100
    private let maxCachedThumbnails = 768
    private let maxConcurrentThumbnailLoads = 16
    private let maxPendingThumbnails = 160
    private let maxConcurrentThumbnailUpgrades = 4
    private let maxPendingThumbnailUpgrades = 96
    @ObservationIgnored private var pendingThumbnailQueue: [PhotoAsset] = []
    @ObservationIgnored private var pendingThumbnailUpgradeQueue: [PhotoAsset] = []

    private func cancelDecodeTask() {
        decodeTask?.cancel()
        decodeTask = nil
        decodeTaskAssetID = nil
        decodeTaskIsFullSensor = false
        activeDecodeToken = nil
    }

    private func cancelFullSensorUpgradeTask() {
        fullSensorUpgradeTask?.cancel()
        fullSensorUpgradeTask = nil
        fullSensorUpgradeAssetID = nil
        activeUpgradeToken = nil
    }

    private func presentPersistenceError(_ message: String) {
        isErrorMessagePersistent = true
        errorMessage = message
    }

    private func invalidateFilterAndNavigationCaches() {
        cachedToolbarAndSpeciesGroups = nil
        cachedFilteredGroups = nil
        cachedFilteredGroupIndexByID = nil
        cachedFlatAssetIDs = nil
        cachedFlatIndexByID = nil
        cachedGroupCountsByFilter = nil
        cachedSuggestionChips = nil
        cachedUnscannedWildlifeGroupCount = nil
        cachedInsightsSnapshot = nil
        cachedDiscoveredSpeciesLabels = nil
        cachedDiscoveredFamilyLabels = nil
    }

    private func invalidateSummaryCaches() {
        cachedSummaryCounts = nil
        cachedUnscannedWildlifeGroupCount = nil
    }

    /// Mutates one or more `PhotoAsset` records in place in `O(|ids|)`, updating `cachedAssetsByIDStorage`
    /// incrementally in `O(1)` per asset without rebuilding 100,000-element indexes.
    ///
    /// Args:
    ///   ids: Target `PhotoAsset.id` values to mutate.
    ///   invalidatesFilters: When `true` (default), invalidates filter & navigation caches; when `false`,
    ///     preserves active filter/navigation caches and invalidates only summary, suggestion-chip, and insights caches.
    ///   mutate: In-place mutation closure applied to each matching `PhotoAsset`.
    func mutateAssetsInPlace(
        ids: [String],
        invalidatesFilters: Bool = true,
        _ mutate: (inout PhotoAsset) -> Void
    ) {
        guard !ids.isEmpty else { return }
        isInPlaceAssetPropertyMutation = true
        defer { isInPlaceAssetPropertyMutation = false }

        var didMutateAny = false
        for id in ids {
            guard let idx = assetIndexByID[id], assets.indices.contains(idx) else { continue }
            mutate(&assets[idx])
            cachedAssetsByIDStorage?[id] = assets[idx]
            didMutateAny = true
        }
        guard didMutateAny else { return }
        invalidateSummaryCaches()
        if invalidatesFilters {
            invalidateFilterAndNavigationCaches()
        } else {
            cachedSuggestionChips = nil
            cachedInsightsSnapshot = nil
        }
    }

    private func mutateAssetInPlace(
        id: String,
        invalidatesFilters: Bool = true,
        _ mutate: (inout PhotoAsset) -> Void
    ) {
        mutateAssetsInPlace(ids: [id], invalidatesFilters: invalidatesFilters, mutate)
    }

    private func mutateAssetInPlace(
        at index: Int,
        invalidatesFilters: Bool = true,
        _ mutate: (inout PhotoAsset) -> Void
    ) {
        guard assets.indices.contains(index) else { return }
        mutateAssetsInPlace(ids: [assets[index].id], invalidatesFilters: invalidatesFilters, mutate)
    }

    private func syncAndBoundCombinedMergedMasterCaches() {
        if focusStackResults.isEmpty && panoramaResults.isEmpty {
            mergedMasterLRUOrder.removeAll()
            return
        }
        mergedMasterLRUOrder.removeAll { entry in
            switch entry.kind {
            case .focusStack: return focusStackResults[entry.groupID] == nil
            case .panorama: return panoramaResults[entry.groupID] == nil
            }
        }
        for key in focusStackResults.keys {
            let entry = MergedMasterCacheKey(kind: .focusStack, groupID: key)
            if !mergedMasterLRUOrder.contains(entry) {
                mergedMasterLRUOrder.append(entry)
            }
        }
        for key in panoramaResults.keys {
            let entry = MergedMasterCacheKey(kind: .panorama, groupID: key)
            if !mergedMasterLRUOrder.contains(entry) {
                mergedMasterLRUOrder.append(entry)
            }
        }
        evictExcessMergedMastersIfNeeded()
    }

    private func evictExcessMergedMastersIfNeeded() {
        guard (focusStackResults.count + panoramaResults.count) > maxCachedMergedMasters else { return }
        let wasPruning = isPruningBoundedResultCache
        isPruningBoundedResultCache = true
        defer { isPruningBoundedResultCache = wasPruning }

        while (focusStackResults.count + panoramaResults.count) > maxCachedMergedMasters,
              !mergedMasterLRUOrder.isEmpty {
            guard let evictIdx = mergedMasterLRUOrder.firstIndex(where: {
                $0.groupID != selectedGroupID && !unsavedMergedGroupIDs.contains($0.groupID)
            }) ?? mergedMasterLRUOrder.firstIndex(where: {
                $0.groupID != selectedGroupID
            }) else {
                break
            }
            let victim = mergedMasterLRUOrder.remove(at: evictIdx)
            switch victim.kind {
            case .focusStack:
                focusStackResults.removeValue(forKey: victim.groupID)
            case .panorama:
                panoramaResults.removeValue(forKey: victim.groupID)
            }
        }
    }

    /// Marks `groupID` as holding an unsaved merged master whose `"Kestrel Masters"` export is
    /// still in flight so memory pressure and LRU eviction never discard its full-resolution buffer.
    ///
    /// Args:
    ///   groupID: Owning `PhotoGroup.id` whose merged master is awaiting persistence.
    ///
    /// Note:
    ///   Aligned with Apple's Human Interface Guidelines
    ///   (https://developer.apple.com/design/human-interface-guidelines) so generated user work is
    ///   never lost before saving completes.
    public func markMergedMasterUnsaved(for groupID: String) {
        unsavedMergedGroupIDs.insert(groupID)
    }

    /// Clears the unsaved protection flag for `groupID` after its `"Kestrel Masters"` save succeeds
    /// and immediately compacts the retained result down to its lightweight Display P3 preview if
    /// `groupID` is not currently open in Loupe.
    ///
    /// Args:
    ///   groupID: Owning `PhotoGroup.id` whose merged master finished saving.
    ///
    /// Note:
    ///   Aligned with Apple's Human Interface Guidelines
    ///   (https://developer.apple.com/design/human-interface-guidelines) to keep background queued
    ///   results immediately viewable without holding multi-gigabyte 16-bit buffers in Unified Memory.
    public func markMergedMasterSavedAndCompactIfBackground(for groupID: String) {
        unsavedMergedGroupIDs.remove(groupID)
        guard groupID != selectedGroupID else { return }
        let wasPruning = isPruningBoundedResultCache
        isPruningBoundedResultCache = true
        defer { isPruningBoundedResultCache = wasPruning }
        if let focus = focusStackResults[groupID], !focus.isCompactedForPreview {
            focusStackResults[groupID] = focus.compactedForPreviewRetention()
        }
        if let pano = panoramaResults[groupID], !pano.isCompactedForPreview {
            panoramaResults[groupID] = pano.compactedForPreviewRetention()
        }
    }

    /// Compacts every saved merged Focus Stack and Panorama master in place to its lightweight
    /// `displayPreviewImage`, preserving all entries for instant viewing while never touching
    /// unsaved in-flight auto-saves.
    ///
    /// Args:
    ///   includingSelected: When `true` (e.g., `.critical` memory pressure), also compacts the
    ///     currently selected group's saved master instead of deleting it.
    ///
    /// Note:
    ///   Aligned with Apple's Human Interface Guidelines
    ///   (https://developer.apple.com/design/human-interface-guidelines) for graceful macOS memory
    ///   management that preserves user-generated computational results.
    public func compactSavedMergedMasters(includingSelected: Bool = false) {
        let candidateGroupIDs = Set(focusStackResults.keys).union(panoramaResults.keys)
        guard !candidateGroupIDs.isEmpty else { return }
        let wasPruning = isPruningBoundedResultCache
        isPruningBoundedResultCache = true
        defer { isPruningBoundedResultCache = wasPruning }
        for groupID in candidateGroupIDs {
            if unsavedMergedGroupIDs.contains(groupID) {
                continue
            }
            if !includingSelected && groupID == selectedGroupID {
                continue
            }
            if let focus = focusStackResults[groupID], !focus.isCompactedForPreview {
                focusStackResults[groupID] = focus.compactedForPreviewRetention()
            }
            if let pano = panoramaResults[groupID], !pano.isCompactedForPreview {
                panoramaResults[groupID] = pano.compactedForPreviewRetention()
            }
        }
    }

    /// Stores a merged `FocusStackResult` under `groupID`, enforcing a combined `16`-master cap across
    /// `focusStackResults` and `panoramaResults` while protecting `selectedGroupID` and unsaved auto-saves.
    func storeFocusStackResult(_ result: FocusStackResult, for groupID: String) {
        isPruningBoundedResultCache = true
        defer { isPruningBoundedResultCache = false }
        let entry = MergedMasterCacheKey(kind: .focusStack, groupID: groupID)
        if let pos = mergedMasterLRUOrder.firstIndex(of: entry) {
            mergedMasterLRUOrder.remove(at: pos)
        }
        mergedMasterLRUOrder.append(entry)
        focusStackResults[groupID] = result
        syncAndBoundCombinedMergedMasterCaches()
    }

    /// Stores a stitched `PanoramaResult` under `groupID`, enforcing a combined `16`-master cap across
    /// `focusStackResults` and `panoramaResults` while protecting `selectedGroupID` and unsaved auto-saves.
    func storePanoramaResult(_ result: PanoramaResult, for groupID: String) {
        isPruningBoundedResultCache = true
        defer { isPruningBoundedResultCache = false }
        let entry = MergedMasterCacheKey(kind: .panorama, groupID: groupID)
        if let pos = mergedMasterLRUOrder.firstIndex(of: entry) {
            mergedMasterLRUOrder.remove(at: pos)
        }
        mergedMasterLRUOrder.append(entry)
        panoramaResults[groupID] = result
        syncAndBoundCombinedMergedMasterCaches()
    }

    // MARK: - Persisted Merged Master Artifacts & Deep-Zoom Manifests

    @discardableResult
    private func enqueueMergedMasterCatalogWrite(
        operationName: String,
        _ work: @escaping @MainActor (SidecarCatalog) async throws -> Void
    ) -> Task<Void, Never> {
        let previous = mergedMasterWriteTail
        let task = Task { @MainActor [weak self] in
            _ = await previous?.value
            guard let self else { return }
            do {
                let cat = try await self.resolveCatalog()
                try await work(cat)
            } catch is CancellationError {
                return
            } catch {
                Self.logger.error(
                    "Merged master catalog \(operationName, privacy: .public) failed: \(error.localizedDescription, privacy: .public)"
                )
                self.presentPersistenceError("Could not save merged master metadata: \(error.localizedDescription)")
            }
        }
        mergedMasterWriteTail = task
        return task
    }

    private static func inferredFocusReferencePreviewPath(for record: MergedMasterRecord) -> String? {
        guard record.kind == .focusBracket else { return nil }
        let anchorPath = record.displayPreviewPath ?? record.coverageMapPath
        guard let anchorPath, !anchorPath.isEmpty else { return nil }
        let parentDir = URL(fileURLWithPath: anchorPath, isDirectory: false).deletingLastPathComponent()
        let candidate = parentDir.appendingPathComponent("reference.jpg", isDirectory: false)
        return FileManager.default.fileExists(atPath: candidate.path) ? candidate.path : nil
    }

    /// Records a persisted Panorama or Focus Stack `MergedMasterRecord` in memory and SQLite
    /// (serialized on `mergedMasterWriteTail`), updating any cached `PanoramaResult` or
    /// `FocusStackResult` with persisted artifact URLs.
    ///
    /// Follows Apple's Human Interface Guidelines
    /// (https://developer.apple.com/design/human-interface-guidelines) so diagnostic alignment,
    /// focus-coverage maps, previews, and deep-zoom tiles survive export, album switches, and relaunches.
    ///
    /// Args:
    ///   record: Persisted `MergedMasterRecord` returned by `MergedMasterArtifactStore`.
    ///   exportedAssetID: Optional exported Apple Photos or disk identifier to associate immediately.
    public func recordPersistedMergedMaster(
        _ record: MergedMasterRecord,
        exportedAssetID: String? = nil
    ) {
        let effectiveRecord: MergedMasterRecord
        if let exportedAssetID, !exportedAssetID.isEmpty {
            effectiveRecord = record.withExportedAssetID(exportedAssetID)
        } else {
            effectiveRecord = record
        }

        linkedMergedMastersByGroupID[effectiveRecord.sourceGroupID] = effectiveRecord
        if let exported = effectiveRecord.exportedAssetID, !exported.isEmpty {
            linkedMergedMastersByExportedAssetID[exported] = effectiveRecord
            savedMasterIdentifierByGroupID[effectiveRecord.sourceGroupID] = exported
        }

        switch effectiveRecord.kind {
        case .panorama:
            if let existing = panoramaResults[effectiveRecord.sourceGroupID] {
                let tileURL = effectiveRecord.tilePyramidDir.map { URL(fileURLWithPath: $0, isDirectory: true) }
                let alignmentURL = effectiveRecord.alignmentMapPath.map { URL(fileURLWithPath: $0, isDirectory: false) }
                let wasPruning = isPruningBoundedResultCache
                isPruningBoundedResultCache = true
                panoramaResults[effectiveRecord.sourceGroupID] = existing.withPersistedArtifacts(
                    tilePyramidURL: tileURL,
                    alignmentMapURL: alignmentURL
                )
                isPruningBoundedResultCache = wasPruning
            }
        case .focusBracket:
            if let existing = focusStackResults[effectiveRecord.sourceGroupID] {
                let coverageURL = effectiveRecord.coverageMapPath.map { URL(fileURLWithPath: $0, isDirectory: false) }
                let previewURL = effectiveRecord.displayPreviewPath.map { URL(fileURLWithPath: $0, isDirectory: false) }
                let referenceURL = Self.inferredFocusReferencePreviewPath(for: effectiveRecord).map {
                    URL(fileURLWithPath: $0, isDirectory: false)
                }
                let wasPruning = isPruningBoundedResultCache
                isPruningBoundedResultCache = true
                focusStackResults[effectiveRecord.sourceGroupID] = existing.withPersistedArtifacts(
                    coverageMapURL: coverageURL,
                    displayPreviewURL: previewURL,
                    referencePreviewURL: referenceURL
                )
                isPruningBoundedResultCache = wasPruning
            }
        case .burst, .single:
            break
        }

        enqueueMergedMasterCatalogWrite(operationName: "save") { cat in
            try await cat.saveMergedMasterRecord(effectiveRecord)
        }
    }

    /// Records a persisted panorama `MergedMasterRecord` in memory and SQLite, updating any cached
    /// `PanoramaResult` with the persisted `alignment.png` and `tiles/` URLs.
    ///
    /// Follows Apple's Human Interface Guidelines
    /// (https://developer.apple.com/design/human-interface-guidelines) so diagnostic alignment
    /// previews remain available after export, album switches, and relaunches.
    ///
    /// Args:
    ///   record: Persisted `MergedMasterRecord` returned by `MergedMasterArtifactStore`.
    public func recordPersistedPanorama(_ record: MergedMasterRecord) {
        recordPersistedMergedMaster(record)
    }

    /// Links an exported Apple Photos or disk asset identifier to the group's persisted master record
    /// so opening `"Kestrel Masters"` reconnects its Alignment, Focus Coverage, and Deep-Zoom diagnostics.
    ///
    /// Follows Apple's Human Interface Guidelines
    /// (https://developer.apple.com/design/human-interface-guidelines).
    ///
    /// Args:
    ///   exportedAssetID: Returned Apple Photos `localIdentifier` or saved file path identifier.
    ///   groupID: Originating `PhotoGroup.id`.
    public func linkExportedMergedMasterIdentifier(_ exportedAssetID: String, forGroupID groupID: String) {
        guard !exportedAssetID.isEmpty else { return }
        savedMasterIdentifierByGroupID[groupID] = exportedAssetID
        guard let existing = linkedMergedMastersByGroupID[groupID] else { return }
        let updated = existing.withExportedAssetID(exportedAssetID)
        linkedMergedMastersByGroupID[groupID] = updated
        linkedMergedMastersByExportedAssetID[exportedAssetID] = updated
        let masterID = updated.masterID
        enqueueMergedMasterCatalogWrite(operationName: "link exported asset") { cat in
            try await cat.updateMergedMasterExportedAssetID(
                masterID: masterID,
                exportedAssetID: exportedAssetID
            )
        }
    }

    /// Hydrates a persisted `MergedMasterRecord` matching an exported asset ID (or its PhotoKit /
    /// local file origin identifier) and warms its diagnostic & preview image caches off `@MainActor`.
    ///
    /// Follows Apple's Human Interface Guidelines
    /// (https://developer.apple.com/design/human-interface-guidelines).
    ///
    /// Args:
    ///   assetID: Target `PhotoAsset.id` to resolve.
    public func hydrateLinkedMergedMaster(forAssetID assetID: String) async {
        guard !assetID.isEmpty else { return }
        let gen = sourceGeneration
        let initialGroupID = owningGroupIDByAssetID[assetID]
        let matchedAsset = asset(forID: assetID)
        let candidates = matchedAsset.map { candidateExportedAssetIDs(for: $0) } ?? [assetID]

        var resolvedRecord: MergedMasterRecord?
        for candidate in candidates {
            if let cached = linkedMergedMastersByExportedAssetID[candidate] {
                resolvedRecord = cached
                break
            }
        }

        if resolvedRecord == nil {
            let cat: SidecarCatalog
            do {
                cat = try await resolveCatalog()
            } catch {
                Self.logger.error("Failed to open catalog while hydrating master for \(assetID): \(error.localizedDescription)")
                return
            }
            guard gen == sourceGeneration, !Task.isCancelled else { return }
            for candidate in candidates {
                if let loaded = await cat.loadMergedMaster(exportedAssetID: candidate) {
                    guard gen == sourceGeneration, !Task.isCancelled else { return }
                    resolvedRecord = loaded
                    break
                }
                guard gen == sourceGeneration, !Task.isCancelled else { return }
            }
        }

        guard gen == sourceGeneration, !Task.isCancelled else { return }

        if let record = resolvedRecord {
            linkedMergedMastersByGroupID[record.sourceGroupID] = record
            linkedMergedMastersByExportedAssetID[assetID] = record
            if let exported = record.exportedAssetID, !exported.isEmpty {
                linkedMergedMastersByExportedAssetID[exported] = record
            }
            for candidate in candidates {
                linkedMergedMastersByExportedAssetID[candidate] = record
            }
            await preloadArtifactImagesIfUncached(for: record, generation: gen)
            guard gen == sourceGeneration, !Task.isCancelled else { return }
        }

        // Automatically generate a cached deep-zoom 1024 px tile pyramid on demand for ANY ultra-wide
        // non-RAW image (> 8,192 px, such as pre-existing panoramas exported into "Kestrel Masters"
        // before commit 6465f9f) so zooming stays razor-sharp at 1:1 native resolution.
        let hasValidPyramid: Bool = {
            guard let dir = resolvedRecord?.tilePyramidDir else { return false }
            return PanoramaTilePyramidManifest.load(from: URL(fileURLWithPath: dir, isDirectory: true)) != nil
        }()
        if !hasValidPyramid,
           let matchedAsset,
           !matchedAsset.metadata.isRAW,
           max(matchedAsset.metadata.pixelWidth ?? 0, matchedAsset.metadata.pixelHeight ?? 0) > 8_192,
           !inFlightPyramidAssetIDs.contains(matchedAsset.id) {
            inFlightPyramidAssetIDs.insert(matchedAsset.id)
            defer {
                if self.sourceGeneration == gen {
                    self.inFlightPyramidAssetIDs.remove(matchedAsset.id)
                }
            }

            let stableMasterID = resolvedRecord?.masterID ?? Self.stableArtifactFolderID(for: matchedAsset.id)
            let masterDir = artifactRootDirectory.appendingPathComponent(stableMasterID, isDirectory: true)
            let tilesDir = masterDir.appendingPathComponent("tiles", isDirectory: true)

            let manifest: PanoramaTilePyramidManifest?
            if let existingManifest = PanoramaTilePyramidManifest.load(from: tilesDir) {
                manifest = existingManifest
            } else {
                if selectedAssetID == matchedAsset.id && gen == sourceGeneration {
                    showTransientHUD("Preparing 1:1 Deep-Zoom Tiles…")
                }
                do {
                    try FileManager.default.createDirectory(at: masterDir, withIntermediateDirectories: true)
                    manifest = try await services.imageRenderer.buildTilePyramid(for: matchedAsset, into: tilesDir)
                } catch is CancellationError {
                    return
                } catch {
                    Self.logger.error("On-demand tile pyramid build failed for \(matchedAsset.id): \(error.localizedDescription)")
                    return
                }
            }
            guard gen == sourceGeneration, !Task.isCancelled, let manifest else { return }

            let exportedKey: String = {
                if case let .photoLibrary(localID) = matchedAsset.origin { return localID }
                return matchedAsset.id
            }()
            let previewPath = resolvedRecord?.displayPreviewPath ?? {
                let candidate = masterDir.appendingPathComponent("preview.jpg", isDirectory: false)
                return FileManager.default.fileExists(atPath: candidate.path) ? candidate.path : nil
            }()
            let updatedRecord = MergedMasterRecord(
                masterID: stableMasterID,
                sourceGroupID: resolvedRecord?.sourceGroupID ?? initialGroupID ?? matchedAsset.id,
                sourceAssetIDs: resolvedRecord?.sourceAssetIDs ?? [matchedAsset.id],
                exportedAssetID: resolvedRecord?.exportedAssetID ?? exportedKey,
                kind: .panorama,
                projection: resolvedRecord?.projection ?? .cylindrical,
                pixelWidth: manifest.width,
                pixelHeight: manifest.height,
                matchedFeatureCount: resolvedRecord?.matchedFeatureCount ?? 0,
                fusedSliceCount: resolvedRecord?.fusedSliceCount ?? 0,
                elapsedSeconds: resolvedRecord?.elapsedSeconds ?? 0.0,
                alignmentMapPath: resolvedRecord?.alignmentMapPath,
                coverageMapPath: resolvedRecord?.coverageMapPath,
                displayPreviewPath: previewPath,
                tilePyramidDir: tilesDir.path,
                createdAt: resolvedRecord?.createdAt ?? Date()
            )
            linkedMergedMastersByGroupID[updatedRecord.sourceGroupID] = updatedRecord
            linkedMergedMastersByExportedAssetID[matchedAsset.id] = updatedRecord
            for candidate in candidates {
                linkedMergedMastersByExportedAssetID[candidate] = updatedRecord
            }
            let writeTask = enqueueMergedMasterCatalogWrite(operationName: "save on-demand pyramid") { cat in
                try await cat.saveMergedMasterRecord(updatedRecord)
            }
            await writeTask.value
            guard gen == sourceGeneration, !Task.isCancelled else { return }
            MergedMasterArtifactStore.enforceDiskQuota(
                maxBytes: MergedMasterArtifactStore.maxDiskCacheBytes,
                excludingMasterID: stableMasterID,
                rootDirectory: artifactRootDirectory
            )
        }
    }

    private static func stableArtifactFolderID(for assetID: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = assetID.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        return "auto-" + String(cleaned).prefix(96)
    }

    /// Hydrates persisted Panorama or Focus Stack artifacts (`preview.jpg`, `alignment.png`,
    /// `coverage.png`, `reference.jpg`, and `tiles/` URL) for `groupID` from SQLite and disk
    /// off `@MainActor` without marking `unsavedMergedGroupIDs`.
    ///
    /// Falls back to `sourceAssetIDs` overlap lookup when background refinement has re-partitioned
    /// a group and changed its deterministic `sourceGroupID`.
    ///
    /// Follows Apple's Human Interface Guidelines
    /// (https://developer.apple.com/design/human-interface-guidelines) so previously merged
    /// masters retain their previews and diagnostic maps across album switches and relaunches.
    ///
    /// Args:
    ///   groupID: Originating `PhotoGroup.id`.
    ///   kind: Optional expected `GroupKind` (`.panorama` or `.focusBracket`); defaults to the
    ///     group's live `kind` when available, or either merged kind when `nil`.
    public func hydrateLinkedMergedMaster(forGroupID groupID: String, kind: GroupKind? = nil) async {
        guard !groupID.isEmpty else { return }
        let gen = sourceGeneration
        let liveGroup = group(forID: groupID)
        let groupAssetIDs = liveGroup?.assetIDs ?? []
        let resolvedKind: GroupKind? = kind ?? {
            guard let gKind = liveGroup?.kind, gKind == .panorama || gKind == .focusBracket else {
                return nil
            }
            return gKind
        }()

        if resolvedKind == .panorama {
            if let existing = panoramaResults[groupID], existing.alignmentMapImage != nil {
                return
            }
        } else if resolvedKind == .focusBracket {
            if let existing = focusStackResults[groupID], existing.coverageMapImage != nil {
                return
            }
        } else {
            if let existing = panoramaResults[groupID], existing.alignmentMapImage != nil {
                return
            }
            if let existing = focusStackResults[groupID], existing.coverageMapImage != nil {
                return
            }
        }

        var record: MergedMasterRecord?
        if let cached = linkedMergedMastersByGroupID[groupID],
           resolvedKind == nil || cached.kind == resolvedKind {
            record = cached
        }
        if record == nil, !groupAssetIDs.isEmpty {
            let memberSet = Set(groupAssetIDs)
            record = linkedMergedMastersByGroupID.values
                .filter { candidate in
                    (resolvedKind == nil || candidate.kind == resolvedKind)
                        && candidate.sourceAssetIDs.contains(where: { memberSet.contains($0) })
                }
                .max(by: { $0.createdAt < $1.createdAt })
        }
        if record == nil {
            let cat: SidecarCatalog
            do {
                cat = try await resolveCatalog()
            } catch {
                Self.logger.error("Failed to open catalog while hydrating group \(groupID): \(error.localizedDescription)")
                return
            }
            guard gen == sourceGeneration, !Task.isCancelled else { return }
            record = await cat.loadMergedMaster(sourceGroupID: groupID, kind: resolvedKind)
            guard gen == sourceGeneration, !Task.isCancelled else { return }
            if record == nil, !groupAssetIDs.isEmpty {
                record = await cat.loadMergedMaster(containingAnySourceAssetIDs: groupAssetIDs, kind: resolvedKind)
                guard gen == sourceGeneration, !Task.isCancelled else { return }
            }
        }
        guard let record, gen == sourceGeneration, !Task.isCancelled else { return }

        linkedMergedMastersByGroupID[groupID] = record
        if let exported = record.exportedAssetID, !exported.isEmpty {
            linkedMergedMastersByExportedAssetID[exported] = record
        }

        switch record.kind {
        case .panorama:
            let previewPath = record.displayPreviewPath
            let alignmentPath = record.alignmentMapPath
            let needsPreview = panoramaResults[groupID] == nil
                && previewPath.map { mergedArtifactImageCache[$0] == nil } == true
            let needsAlignment = alignmentPath.map { mergedArtifactImageCache[$0] == nil } == true

            let decoded: (preview: CGImage?, alignment: CGImage?) = await Task.detached(priority: .utility) {
                let p = needsPreview ? MergedMasterArtifactStore.loadCGImage(atPath: previewPath) : nil
                let a = needsAlignment ? MergedMasterArtifactStore.loadCGImage(atPath: alignmentPath) : nil
                return (p, a)
            }.value

            guard gen == sourceGeneration, !Task.isCancelled else { return }

            if let p = decoded.preview, let path = previewPath {
                cacheMergedArtifactImage(p, forPath: path)
            }
            if let a = decoded.alignment, let path = alignmentPath {
                cacheMergedArtifactImage(a, forPath: path)
            }

            let loadedPreview = previewPath.flatMap { decoded.preview ?? mergedArtifactImageCache[$0] }
            let loadedAlignment = alignmentPath.flatMap { decoded.alignment ?? mergedArtifactImageCache[$0] }
            let tileURL = record.tilePyramidDir.map { URL(fileURLWithPath: $0, isDirectory: true) }
            let alignmentURL = record.alignmentMapPath.map { URL(fileURLWithPath: $0, isDirectory: false) }

            if let current = panoramaResults[groupID] {
                if current.alignmentMapImage == nil || current.tilePyramidURL == nil || current.alignmentMapURL == nil {
                    let updated = PanoramaResult(
                        groupID: current.groupID,
                        stitchedImage: current.stitchedImage,
                        resolvedProjection: current.resolvedProjection,
                        pixelWidth: current.pixelWidth,
                        pixelHeight: current.pixelHeight,
                        elapsedSeconds: current.elapsedSeconds,
                        alignmentMapImage: current.alignmentMapImage ?? loadedAlignment,
                        matchedFeatureCount: current.matchedFeatureCount,
                        displayPreviewImage: current.displayPreviewImage ?? loadedPreview,
                        isCompactedForPreview: current.isCompactedForPreview,
                        tilePyramidURL: current.tilePyramidURL ?? tileURL,
                        alignmentMapURL: current.alignmentMapURL ?? alignmentURL
                    )
                    let wasPruning = isPruningBoundedResultCache
                    isPruningBoundedResultCache = true
                    panoramaResults[groupID] = updated
                    isPruningBoundedResultCache = wasPruning
                }
            } else if let preview = loadedPreview {
                let hydrated = PanoramaResult(
                    groupID: groupID,
                    stitchedImage: preview,
                    resolvedProjection: record.projection ?? .auto,
                    pixelWidth: record.pixelWidth,
                    pixelHeight: record.pixelHeight,
                    elapsedSeconds: record.elapsedSeconds,
                    alignmentMapImage: loadedAlignment,
                    matchedFeatureCount: record.matchedFeatureCount,
                    displayPreviewImage: preview,
                    isCompactedForPreview: true,
                    tilePyramidURL: tileURL,
                    alignmentMapURL: alignmentURL
                )
                storePanoramaResult(hydrated, for: groupID)
            }

        case .focusBracket:
            let previewPath = record.displayPreviewPath
            let coveragePath = record.coverageMapPath
            let referencePath = Self.inferredFocusReferencePreviewPath(for: record)
            let needsPreview = focusStackResults[groupID] == nil
                && previewPath.map { mergedArtifactImageCache[$0] == nil } == true
            let needsCoverage = coveragePath.map { mergedArtifactImageCache[$0] == nil } == true
            let needsReference = referencePath.map { mergedArtifactImageCache[$0] == nil } == true

            let decoded: (preview: CGImage?, coverage: CGImage?, reference: CGImage?) = await Task.detached(priority: .utility) {
                let p = needsPreview ? MergedMasterArtifactStore.loadCGImage(atPath: previewPath) : nil
                let c = needsCoverage ? MergedMasterArtifactStore.loadCGImage(atPath: coveragePath) : nil
                let r = needsReference ? MergedMasterArtifactStore.loadCGImage(atPath: referencePath) : nil
                return (p, c, r)
            }.value

            guard gen == sourceGeneration, !Task.isCancelled else { return }

            if let p = decoded.preview, let path = previewPath {
                cacheMergedArtifactImage(p, forPath: path)
            }
            if let c = decoded.coverage, let path = coveragePath {
                cacheMergedArtifactImage(c, forPath: path)
            }
            if let r = decoded.reference, let path = referencePath {
                cacheMergedArtifactImage(r, forPath: path)
            }

            let loadedPreview = previewPath.flatMap { decoded.preview ?? mergedArtifactImageCache[$0] }
            let loadedCoverage = coveragePath.flatMap { decoded.coverage ?? mergedArtifactImageCache[$0] }
            let loadedReference = referencePath.flatMap { decoded.reference ?? mergedArtifactImageCache[$0] }
            let coverageURL = coveragePath.map { URL(fileURLWithPath: $0, isDirectory: false) }
            let previewURL = previewPath.map { URL(fileURLWithPath: $0, isDirectory: false) }
            let referenceURL = referencePath.map { URL(fileURLWithPath: $0, isDirectory: false) }

            if let current = focusStackResults[groupID] {
                if current.coverageMapImage == nil
                    || current.referencePreviewImage == nil
                    || current.coverageMapURL == nil
                    || current.displayPreviewURL == nil
                    || current.referencePreviewURL == nil {
                    let updated = FocusStackResult(
                        groupID: current.groupID,
                        fusedImage: current.fusedImage,
                        coverageMapImage: current.coverageMapImage ?? loadedCoverage,
                        referencePreviewImage: current.referencePreviewImage ?? loadedReference,
                        fusedSliceCount: current.fusedSliceCount,
                        elapsedSeconds: current.elapsedSeconds,
                        displayPreviewImage: current.displayPreviewImage ?? loadedPreview,
                        pixelWidth: current.pixelWidth,
                        pixelHeight: current.pixelHeight,
                        isCompactedForPreview: current.isCompactedForPreview,
                        coverageMapURL: current.coverageMapURL ?? coverageURL,
                        displayPreviewURL: current.displayPreviewURL ?? previewURL,
                        referencePreviewURL: current.referencePreviewURL ?? referenceURL
                    )
                    let wasPruning = isPruningBoundedResultCache
                    isPruningBoundedResultCache = true
                    focusStackResults[groupID] = updated
                    isPruningBoundedResultCache = wasPruning
                }
            } else if let preview = loadedPreview {
                let hydrated = FocusStackResult(
                    groupID: groupID,
                    fusedImage: preview,
                    coverageMapImage: loadedCoverage,
                    referencePreviewImage: loadedReference,
                    fusedSliceCount: max(record.fusedSliceCount, record.sourceAssetIDs.count),
                    elapsedSeconds: record.elapsedSeconds,
                    displayPreviewImage: preview,
                    pixelWidth: record.pixelWidth > 0 ? record.pixelWidth : preview.width,
                    pixelHeight: record.pixelHeight > 0 ? record.pixelHeight : preview.height,
                    isCompactedForPreview: true,
                    coverageMapURL: coverageURL,
                    displayPreviewURL: previewURL,
                    referencePreviewURL: referenceURL
                )
                storeFocusStackResult(hydrated, for: groupID)
            }

        case .burst, .single:
            break
        }
    }

    /// Locates the originating source `PhotoGroup` for a persisted `MergedMasterRecord` (by exact
    /// `sourceGroupID` or by maximal `sourceAssetIDs` overlap when refinement re-partitioned the
    /// group), selects it, hides the merged overlay so source frames are immediately inspectable,
    /// and switches to `Loupe`.
    ///
    /// Follows Apple's Human Interface Guidelines
    /// (https://developer.apple.com/design/human-interface-guidelines) for direct provenance
    /// navigation between exported masters and their source frames.
    ///
    /// Args:
    ///   record: Persisted `MergedMasterRecord` describing the originating source group and frames.
    ///
    /// Returns:
    ///   `true` if the originating source group exists in the current session and was selected; `false` otherwise.
    @discardableResult
    public func jumpToSourceFrames(for record: MergedMasterRecord) -> Bool {
        var resolvedGroup = group(forID: record.sourceGroupID)
        if resolvedGroup == nil, !record.sourceAssetIDs.isEmpty {
            var overlapCounts: [String: Int] = [:]
            for assetID in record.sourceAssetIDs {
                if let ownerID = owningGroupIDByAssetID[assetID] {
                    overlapCounts[ownerID, default: 0] += 1
                }
            }
            if let bestGroupID = overlapCounts.max(by: { $0.value < $1.value })?.key {
                resolvedGroup = group(forID: bestGroupID)
            }
        }
        guard let targetGroup = resolvedGroup else { return false }

        if targetGroup.id != record.sourceGroupID {
            rekeyMergedMasterState(from: record.sourceGroupID, to: targetGroup.id)
            if linkedMergedMastersByGroupID[targetGroup.id] == nil {
                linkedMergedMastersByGroupID[targetGroup.id] = record
            }
            if let exported = record.exportedAssetID,
               !exported.isEmpty,
               savedMasterIdentifierByGroupID[targetGroup.id] == nil {
                savedMasterIdentifierByGroupID[targetGroup.id] = exported
            }
        }

        dismissCompletedMergeBanner()
        showWildlifeProgressPopover = false
        showBackgroundMergesPopover = false
        if !filteredGroups.contains(where: { $0.id == targetGroup.id }) {
            clearAllFilters()
        }
        isCompareModeActive = false
        resetViewportTransform()
        ContextualWorkflowController.shared(for: self).hiddenMergedGroupIDs.insert(targetGroup.id)
        selectGroup(targetGroup)
        workspaceMode = .loupe
        return true
    }

    /// Locates and opens the originating source frames for an exported merged master asset ID
    /// (such as an entry in `"Kestrel Masters"`).
    ///
    /// Args:
    ///   assetID: Exported `PhotoAsset.id` (or its underlying PhotoKit / local file identifier).
    ///
    /// Returns:
    ///   `true` if a linked `MergedMasterRecord` and its source group were found in the current session.
    @discardableResult
    public func jumpToSourceFrames(forExportedAssetID assetID: String) -> Bool {
        guard !assetID.isEmpty else { return false }
        let candidates = asset(forID: assetID).map { candidateExportedAssetIDs(for: $0) } ?? [assetID]
        for candidate in candidates {
            if let record = linkedMergedMastersByExportedAssetID[candidate] {
                return jumpToSourceFrames(for: record)
            }
        }
        return false
    }

    private func rekeyMergedMasterState(from oldGroupID: String, to newGroupID: String) {
        guard oldGroupID != newGroupID else { return }
        let wasPruning = isPruningBoundedResultCache
        isPruningBoundedResultCache = true
        defer { isPruningBoundedResultCache = wasPruning }

        if let fs = focusStackResults.removeValue(forKey: oldGroupID) {
            if focusStackResults[newGroupID] == nil {
                let rekeyed = FocusStackResult(
                    groupID: newGroupID,
                    fusedImage: fs.fusedImage,
                    coverageMapImage: fs.coverageMapImage,
                    referencePreviewImage: fs.referencePreviewImage,
                    fusedSliceCount: fs.fusedSliceCount,
                    elapsedSeconds: fs.elapsedSeconds,
                    displayPreviewImage: fs.displayPreviewImage,
                    pixelWidth: fs.pixelWidth,
                    pixelHeight: fs.pixelHeight,
                    isCompactedForPreview: fs.isCompactedForPreview,
                    coverageMapURL: fs.coverageMapURL,
                    displayPreviewURL: fs.displayPreviewURL,
                    referencePreviewURL: fs.referencePreviewURL
                )
                focusStackResults[newGroupID] = rekeyed
            }
            let oldEntry = MergedMasterCacheKey(kind: .focusStack, groupID: oldGroupID)
            let newEntry = MergedMasterCacheKey(kind: .focusStack, groupID: newGroupID)
            if let idx = mergedMasterLRUOrder.firstIndex(of: oldEntry) {
                mergedMasterLRUOrder[idx] = newEntry
            }
        }

        if let pano = panoramaResults.removeValue(forKey: oldGroupID) {
            if panoramaResults[newGroupID] == nil {
                let rekeyed = PanoramaResult(
                    groupID: newGroupID,
                    stitchedImage: pano.stitchedImage,
                    resolvedProjection: pano.resolvedProjection,
                    pixelWidth: pano.pixelWidth,
                    pixelHeight: pano.pixelHeight,
                    elapsedSeconds: pano.elapsedSeconds,
                    alignmentMapImage: pano.alignmentMapImage,
                    matchedFeatureCount: pano.matchedFeatureCount,
                    displayPreviewImage: pano.displayPreviewImage,
                    isCompactedForPreview: pano.isCompactedForPreview,
                    tilePyramidURL: pano.tilePyramidURL,
                    alignmentMapURL: pano.alignmentMapURL
                )
                panoramaResults[newGroupID] = rekeyed
            }
            let oldEntry = MergedMasterCacheKey(kind: .panorama, groupID: oldGroupID)
            let newEntry = MergedMasterCacheKey(kind: .panorama, groupID: newGroupID)
            if let idx = mergedMasterLRUOrder.firstIndex(of: oldEntry) {
                mergedMasterLRUOrder[idx] = newEntry
            }
        }

        if unsavedMergedGroupIDs.remove(oldGroupID) != nil {
            unsavedMergedGroupIDs.insert(newGroupID)
        }
        if let savedID = savedMasterIdentifierByGroupID.removeValue(forKey: oldGroupID),
           savedMasterIdentifierByGroupID[newGroupID] == nil {
            savedMasterIdentifierByGroupID[newGroupID] = savedID
        }
        if let linked = linkedMergedMastersByGroupID.removeValue(forKey: oldGroupID),
           linkedMergedMastersByGroupID[newGroupID] == nil {
            linkedMergedMastersByGroupID[newGroupID] = linked
        }
        if let excluded = excludedFocusSliceIDs.removeValue(forKey: oldGroupID),
           excludedFocusSliceIDs[newGroupID] == nil {
            if let newGroup = group(forID: newGroupID) {
                let liveExcluded = excluded.intersection(newGroup.assetIDs)
                if !liveExcluded.isEmpty {
                    excludedFocusSliceIDs[newGroupID] = liveExcluded
                }
            } else {
                excludedFocusSliceIDs[newGroupID] = excluded
            }
        }
        let workflow = ContextualWorkflowController.shared(for: self)
        if workflow.hiddenMergedGroupIDs.remove(oldGroupID) != nil {
            workflow.hiddenMergedGroupIDs.insert(newGroupID)
        }
    }

    /// Returns the persisted `MergedMasterRecord` linked to `selectedAsset`, if any.
    ///
    /// Follows Apple's Human Interface Guidelines
    /// (https://developer.apple.com/design/human-interface-guidelines).
    ///
    /// Returns:
    ///   The matching `MergedMasterRecord`, or `nil` when the selected photo is not a linked master.
    public func activeLinkedMergedMasterForSelectedAsset() -> MergedMasterRecord? {
        guard let asset = selectedAsset else { return nil }
        for candidate in candidateExportedAssetIDs(for: asset) {
            if let record = linkedMergedMastersByExportedAssetID[candidate] {
                return record
            }
        }
        return nil
    }

    /// Returns a decoded `alignment.png` or `preview.jpg` image from the bounded 12-entry LRU cache,
    /// loading from disk via `MergedMasterArtifactStore` on a cache miss.
    ///
    /// Follows Apple's Human Interface Guidelines
    /// (https://developer.apple.com/design/human-interface-guidelines).
    ///
    /// Args:
    ///   path: Absolute file path to the persisted image artifact.
    ///
    /// Returns:
    ///   Cached or freshly decoded `CGImage`, or `nil` if unavailable.
    public func cachedArtifactImage(atPath path: String?) -> CGImage? {
        guard let path, !path.isEmpty else { return nil }
        if let cached = mergedArtifactImageCache[path] {
            if let idx = mergedArtifactImageLRU.firstIndex(of: path) {
                mergedArtifactImageLRU.remove(at: idx)
            }
            mergedArtifactImageLRU.append(path)
            return cached
        }
        guard let loaded = MergedMasterArtifactStore.loadCGImage(atPath: path) else {
            return nil
        }
        cacheMergedArtifactImage(loaded, forPath: path)
        return loaded
    }

    /// Loads and caches a deep-zoom `PanoramaTilePyramidManifest` from a tile pyramid directory.
    ///
    /// Follows Apple's Human Interface Guidelines
    /// (https://developer.apple.com/design/human-interface-guidelines).
    ///
    /// Args:
    ///   url: Directory URL containing `manifest.json` and `tiles/`.
    ///
    /// Returns:
    ///   Decoded `PanoramaTilePyramidManifest`, or `nil` if missing or unreadable.
    public func manifestForTilePyramid(at url: URL?) -> PanoramaTilePyramidManifest? {
        guard let url else { return nil }
        let key = url.standardizedFileURL.path
        if let cached = tilePyramidManifestCache[key] {
            if let idx = tilePyramidManifestLRU.firstIndex(of: key) {
                tilePyramidManifestLRU.remove(at: idx)
            }
            tilePyramidManifestLRU.append(key)
            return cached
        }
        guard let loaded = PanoramaTilePyramidManifest.load(from: url) else {
            return nil
        }
        tilePyramidManifestCache[key] = loaded
        tilePyramidManifestLRU.append(key)
        while tilePyramidManifestCache.count > maxCachedTilePyramidManifests, !tilePyramidManifestLRU.isEmpty {
            let victim = tilePyramidManifestLRU.removeFirst()
            tilePyramidManifestCache.removeValue(forKey: victim)
        }
        return loaded
    }

    private func candidateExportedAssetIDs(for asset: PhotoAsset) -> [String] {
        var ids: [String] = [asset.id]
        switch asset.origin {
        case let .photoLibrary(localID):
            if !localID.isEmpty, localID != asset.id {
                ids.append(localID)
            }
        case let .localFile(url):
            let path = url.path
            if !path.isEmpty, path != asset.id {
                ids.append(path)
            }
        }
        return ids
    }

    private func cacheMergedArtifactImage(_ image: CGImage, forPath path: String) {
        mergedArtifactImageCache[path] = image
        if let idx = mergedArtifactImageLRU.firstIndex(of: path) {
            mergedArtifactImageLRU.remove(at: idx)
        }
        mergedArtifactImageLRU.append(path)
        while mergedArtifactImageCache.count > maxCachedMergedArtifactImages, !mergedArtifactImageLRU.isEmpty {
            let victim = mergedArtifactImageLRU.removeFirst()
            mergedArtifactImageCache.removeValue(forKey: victim)
        }
    }

    private func clearMergedArtifactImageCache() {
        mergedArtifactImageCache.removeAll()
        mergedArtifactImageLRU.removeAll()
    }

    private func preloadArtifactImagesIfUncached(for record: MergedMasterRecord, generation: UInt64) async {
        let previewPath = record.displayPreviewPath
        let alignmentPath = record.alignmentMapPath
        let coveragePath = record.coverageMapPath
        let referencePath = Self.inferredFocusReferencePreviewPath(for: record)
        let shouldLoadPreview = previewPath.map { mergedArtifactImageCache[$0] == nil } == true
        let shouldLoadAlignment = alignmentPath.map { mergedArtifactImageCache[$0] == nil } == true
        let shouldLoadCoverage = coveragePath.map { mergedArtifactImageCache[$0] == nil } == true
        let shouldLoadReference = referencePath.map { mergedArtifactImageCache[$0] == nil } == true
        guard shouldLoadPreview || shouldLoadAlignment || shouldLoadCoverage || shouldLoadReference else { return }

        let loaded: (preview: CGImage?, alignment: CGImage?, coverage: CGImage?, reference: CGImage?) = await Task.detached(priority: .utility) {
            let p = shouldLoadPreview ? MergedMasterArtifactStore.loadCGImage(atPath: previewPath) : nil
            let a = shouldLoadAlignment ? MergedMasterArtifactStore.loadCGImage(atPath: alignmentPath) : nil
            let c = shouldLoadCoverage ? MergedMasterArtifactStore.loadCGImage(atPath: coveragePath) : nil
            let r = shouldLoadReference ? MergedMasterArtifactStore.loadCGImage(atPath: referencePath) : nil
            return (p, a, c, r)
        }.value

        guard generation == sourceGeneration, !Task.isCancelled else { return }

        if let p = loaded.preview, let path = previewPath {
            cacheMergedArtifactImage(p, forPath: path)
        }
        if let a = loaded.alignment, let path = alignmentPath {
            cacheMergedArtifactImage(a, forPath: path)
        }
        if let c = loaded.coverage, let path = coveragePath {
            cacheMergedArtifactImage(c, forPath: path)
        }
        if let r = loaded.reference, let path = referencePath {
            cacheMergedArtifactImage(r, forPath: path)
        }
    }

    private func activePanoramaNativeDimensions() -> (width: Int, height: Int)? {
        if let gid = selectedGroupID,
           let pano = panoramaResults[gid],
           pano.pixelWidth > 0,
           pano.pixelHeight > 0,
           ContextualWorkflowController.shared(for: self).isShowingMergedOverlay(for: gid, state: self) {
            return (pano.pixelWidth, pano.pixelHeight)
        }
        if let linked = activeLinkedMergedMasterForSelectedAsset(),
           linked.kind == .panorama,
           linked.pixelWidth > 0,
           linked.pixelHeight > 0 {
            return (linked.pixelWidth, linked.pixelHeight)
        }
        return nil
    }

    /// Applies batch updates or removals to `speciesPredictions`, enforcing the `1,024`-entry LRU cap with a single cache invalidation.
    func applySpeciesPredictionUpdates(_ updates: [String: SpeciesPrediction?]) {
        guard !updates.isEmpty else { return }
        isBatchMutatingSpeciesPredictions = true
        defer {
            isBatchMutatingSpeciesPredictions = false
            invalidateFilterAndNavigationCaches()
        }
        var removedIDs = Set<String>()
        for (id, maybePred) in updates {
            if let pred = maybePred {
                let existed = (speciesPredictions[id] != nil)
                speciesPredictions[id] = pred
                if existed, let pos = speciesPredictionLRUOrder.firstIndex(of: id) {
                    speciesPredictionLRUOrder.remove(at: pos)
                }
                speciesPredictionLRUOrder.append(id)
            } else {
                if speciesPredictions.removeValue(forKey: id) != nil {
                    removedIDs.insert(id)
                }
            }
        }
        if !removedIDs.isEmpty {
            speciesPredictionLRUOrder.removeAll { removedIDs.contains($0) }
        }
        while speciesPredictions.count > maxCachedSpeciesPredictions, !speciesPredictionLRUOrder.isEmpty {
            let evicted = speciesPredictionLRUOrder.removeFirst()
            speciesPredictions.removeValue(forKey: evicted)
        }
    }

    private func rebuildAssetIndexes() {
        cachedAssetsByIDStorage = nil
        invalidateSummaryCaches()
        invalidateFilterAndNavigationCaches()
        var idxMap: [String: Int] = [:]
        idxMap.reserveCapacity(assets.count)
        for (i, item) in assets.enumerated() where idxMap[item.id] == nil {
            idxMap[item.id] = i
        }
        assetIndexByID = idxMap
    }

    private func rebuildGroupIndexes() {
        invalidateSummaryCaches()
        invalidateFilterAndNavigationCaches()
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

    /// Marks the given asset IDs as belonging to user-mutated groups (culling, deletion,
    /// split, merge, or reclassification) so background multi-signal group refinement never
    /// overwrites live user edits or resurrects deleted frames.
    ///
    /// Args:
    ///   assetIDs: Member `PhotoAsset.id` values of the user-mutated group(s).
    ///
    /// Note:
    ///   Follows Apple's Human Interface Guidelines (https://developer.apple.com/design/human-interface-guidelines)
    ///   for preserving explicit user curation over background automatic categorization.
    public func recordUserGroupMutation(forAssetIDs assetIDs: [String]) {
        guard !assetIDs.isEmpty else { return }
        userLockedGroupAssetIDs.formUnion(assetIDs)
    }

    private func setGroupsAsSystemUpdate(_ nextGroups: [PhotoGroup]) {
        isSystemGroupUpdate = true
        defer { isSystemGroupUpdate = false }
        groups = nextGroups
    }

    private func recordExternalGroupDiffIfNeeded(oldGroups: [PhotoGroup], newGroups: [PhotoGroup]) {
        let oldCount = oldGroups.count
        let newCount = newGroups.count
        let minCount = min(oldCount, newCount)
        var prefix = 0
        while prefix < minCount && oldGroups[prefix] == newGroups[prefix] {
            prefix += 1
        }
        var suffix = 0
        while suffix < (minCount - prefix)
            && oldGroups[oldCount - 1 - suffix] == newGroups[newCount - 1 - suffix] {
            suffix += 1
        }
        let oldEnd = oldCount - suffix
        let newEnd = newCount - suffix
        guard prefix < oldEnd || prefix < newEnd else { return }
        var mutatedIDs: [String] = []
        for idx in prefix..<oldEnd {
            mutatedIDs.append(contentsOf: oldGroups[idx].assetIDs)
        }
        for idx in prefix..<newEnd {
            mutatedIDs.append(contentsOf: newGroups[idx].assetIDs)
        }
        recordUserGroupMutation(forAssetIDs: mutatedIDs)
    }

    /// Enforces `O(N)` referential integrity between `candidateGroups` and currently live `assets`,
    /// excluding any staged-for-deletion assets, dropping empty groups, normalizing 1-frame groups
    /// to `.single` with `recommendedAssetID = nil`, and repairing stale `recommendedAssetID` links.
    ///
    /// Args:
    ///   candidateGroups: Proposed `PhotoGroup` collection to validate against live session assets.
    ///
    /// Returns:
    ///   Sanitized `PhotoGroup` array containing exclusively live, non-staged asset references.
    ///
    /// Note:
    ///   Follows Apple's Human Interface Guidelines (https://developer.apple.com/design/human-interface-guidelines)
    ///   for predictable state consistency across live culling and background indexing.
    private func sanitizeGroupsAgainstLiveAssets(_ candidateGroups: [PhotoGroup]) -> [PhotoGroup] {
        guard !candidateGroups.isEmpty else { return [] }
        let stagedIDs: Set<String> = stagedPhotoDeletions.isEmpty
            ? []
            : Set(stagedPhotoDeletions.map(\.assetID))

        var sanitized: [PhotoGroup] = []
        sanitized.reserveCapacity(candidateGroups.count)

        for grp in candidateGroups {
            guard !grp.assetIDs.isEmpty else { continue }

            var allLive = true
            for id in grp.assetIDs {
                if assetIndexByID[id] == nil || stagedIDs.contains(id) {
                    allLive = false
                    break
                }
            }

            if allLive {
                if grp.assetIDs.count == 1 {
                    if grp.kind == .single && grp.recommendedAssetID == nil {
                        sanitized.append(grp)
                    } else {
                        var normalized = grp
                        normalized.kind = .single
                        normalized.recommendedAssetID = nil
                        sanitized.append(normalized)
                    }
                    continue
                }
                if let rec = grp.recommendedAssetID, !grp.assetIDs.contains(rec) {
                    var repaired = grp
                    let remainingMembers = repaired.assetIDs.compactMap { asset(forID: $0) }
                    repaired.recommendedAssetID = remainingMembers
                        .filter { $0.sharpnessScore != nil }
                        .max(by: { ($0.sharpnessScore ?? 0) < ($1.sharpnessScore ?? 0) })?.id
                    sanitized.append(repaired)
                } else {
                    sanitized.append(grp)
                }
                continue
            }

            var liveIDs: [String] = []
            liveIDs.reserveCapacity(grp.assetIDs.count)
            for id in grp.assetIDs where assetIndexByID[id] != nil && !stagedIDs.contains(id) {
                liveIDs.append(id)
            }
            guard !liveIDs.isEmpty else { continue }

            var updated = grp
            updated.assetIDs = liveIDs
            if liveIDs.count == 1 {
                updated.kind = .single
                updated.recommendedAssetID = nil
            } else if let rec = updated.recommendedAssetID, !liveIDs.contains(rec) {
                let remainingMembers = liveIDs.compactMap { asset(forID: $0) }
                updated.recommendedAssetID = remainingMembers
                    .filter { $0.sharpnessScore != nil }
                    .max(by: { ($0.sharpnessScore ?? 0) < ($1.sharpnessScore ?? 0) })?.id
            }
            sanitized.append(updated)
        }

        return sanitized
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
        self.undoManager.levelsOfUndo = 32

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
        if defaults.object(forKey: PreferenceKey.stageApplePhotosDeletions) != nil {
            self.stageApplePhotosDeletions = defaults.bool(forKey: PreferenceKey.stageApplePhotosDeletions)
        }

        startMemoryWatchdogIfNeeded()
    }

    private func startMemoryWatchdogIfNeeded() {
        guard memoryWatchdog == nil else { return }
        memoryWatchdog = UnifiedMemoryWatchdog(
            softCeilingBytes: 1_600 * 1_048_576,
            hardCeilingBytes: 2_200 * 1_048_576,
            intervalSeconds: 2.0
        ) { [weak self] level, bytes in
            Task { @MainActor [weak self] in
                await self?.handleMemoryWatchdogPressure(level, footprintBytes: bytes)
            }
        }
    }

    private func stopMemoryWatchdog() {
        memoryWatchdog?.stop()
        memoryWatchdog = nil
    }

    private func yieldForMemoryBackpressureIfNeeded() async {
        if memoryWatchdog?.isBackpressureActive == true, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(350))
        }
    }

    /// Proactively trims transient GPU textures, PhotoKit proxy caches, `@MainActor` thumbnail/species/merge
    /// caches, and idle Core ML weights when Apple Silicon Unified Memory crosses soft or hard ceilings.
    ///
    /// Args:
    ///   level: Observed `UnifiedMemoryWatchdog.PressureLevel` (`.normal`, `.elevated`, or `.critical`).
    ///   footprintBytes: Optional measured `phys_footprint` in bytes (`0` when invoked manually in tests).
    ///
    /// Note:
    ///   Follows Apple's Human Interface Guidelines (https://developer.apple.com/design/human-interface-guidelines)
    ///   for resource-respectful macOS responsiveness while preserving the user's active selection.
    @MainActor
    public func handleMemoryWatchdogPressure(
        _ level: UnifiedMemoryWatchdog.PressureLevel,
        footprintBytes: UInt64 = 0
    ) async {
        guard level >= .elevated else { return }
        if footprintBytes > 0 {
            Self.logger.notice(
                "Memory watchdog pressure \(String(describing: level), privacy: .public) at \(footprintBytes / 1_048_576) MB"
            )
        }

        // 1. Trim GPU TextureCache & Core Image intermediates.
        services.imageRenderer.trimCaches(targetBytes: level >= .critical ? 0 : 128 * 1_048_576)

        // 2. Trim transient PhotoKit preheat/proxy/clone caches.
        services.photoSource.trimTransientCaches(keepFocusedOnly: level < .critical)

        // 3. Trim @MainActor caches while preserving the active group, selection & visible gallery scroll buffer.
        clearMergedArtifactImageCache()
        tilePyramidManifestCache.removeAll()
        tilePyramidManifestLRU.removeAll()
        let thumbnailTrimCap = (workspaceMode == .gallery) ? 288 : 96
        if thumbnails.count > thumbnailTrimCap {
            var protectedThumbIDs = Set<String>()
            if let selID = selectedAssetID {
                protectedThumbIDs.insert(selID)
            }
            if let candID = compareCandidateAssetID {
                protectedThumbIDs.insert(candID)
            }
            protectedThumbIDs.formUnion(selectedAssetIDs)
            if let grp = selectedGroup {
                protectedThumbIDs.formUnion(grp.assetIDs)
            }
            for gid in selectedGroupIDs {
                if let primary = group(forID: gid)?.primaryAssetID {
                    protectedThumbIDs.insert(primary)
                }
            }

            thumbnailLRUOrder.removeAll { thumbnails[$0] == nil }
            let tracked = Set(thumbnailLRUOrder)
            for key in thumbnails.keys where !tracked.contains(key) {
                thumbnailLRUOrder.append(key)
            }
            while thumbnails.count > thumbnailTrimCap {
                if let evictIdx = thumbnailLRUOrder.firstIndex(where: { !protectedThumbIDs.contains($0) }) {
                    let evicted = thumbnailLRUOrder.remove(at: evictIdx)
                    thumbnails.removeValue(forKey: evicted)
                    crispThumbnailAssetIDs.remove(evicted)
                } else if let fallbackIdx = thumbnailLRUOrder.firstIndex(where: { $0 != selectedAssetID }) {
                    let evicted = thumbnailLRUOrder.remove(at: fallbackIdx)
                    thumbnails.removeValue(forKey: evicted)
                    crispThumbnailAssetIDs.remove(evicted)
                } else {
                    break
                }
            }
        }

        if speciesPredictions.count > 256 {
            var protectedPredIDs = Set<String>()
            if let selID = selectedAssetID {
                protectedPredIDs.insert(selID)
            }
            if let grp = selectedGroup {
                protectedPredIDs.formUnion(grp.assetIDs)
            }
            isBatchMutatingSpeciesPredictions = true
            speciesPredictionLRUOrder.removeAll { speciesPredictions[$0] == nil }
            let tracked = Set(speciesPredictionLRUOrder)
            for key in speciesPredictions.keys where !tracked.contains(key) {
                speciesPredictionLRUOrder.append(key)
            }
            var didRemoveAnyPrediction = false
            while speciesPredictions.count > 256, !speciesPredictionLRUOrder.isEmpty {
                let evictIdx = speciesPredictionLRUOrder.firstIndex(where: { !protectedPredIDs.contains($0) }) ?? 0
                let evicted = speciesPredictionLRUOrder.remove(at: evictIdx)
                if speciesPredictions.removeValue(forKey: evicted) != nil {
                    didRemoveAnyPrediction = true
                }
            }
            isBatchMutatingSpeciesPredictions = false
            if didRemoveAnyPrediction {
                invalidateFilterAndNavigationCaches()
            }
        }

        // Compact saved Focus Stack & Panorama masters in place down to their lightweight Display P3
        // previews instead of deleting them, while never touching unsaved in-flight auto-saves so
        // every queued result stays immediately viewable when returning to its group in Loupe.
        if !focusStackResults.isEmpty || !panoramaResults.isEmpty {
            compactSavedMergedMasters(includingSelected: level >= .critical)
        }

        if level >= .critical {
            if workspaceMode != .loupe {
                cancelDecodeTask()
                cancelFullSensorUpgradeTask()
                activeFrame = nil
                activeFrameAssetID = nil
                activeFallbackImage = nil
            } else if zoomScale <= 1.05,
                      let currentFrame = activeFrame,
                      (currentFrame.tier == .fullSensor || currentFrame.isFullSensor) {
                cancelFullSensorUpgradeTask()
                if let id = selectedAssetID {
                    activeFallbackImage = currentFrame.previewCGImage ?? thumbnails[id]
                    activeFrame = nil
                    activeFrameAssetID = nil
                    loadFullResolution(
                        for: id,
                        fullSensorResolution: false,
                        isRapidScrub: false
                    )
                }
            }
        }

        // 4. Unload idle ~240 MB Core ML / taxonomy runtime weights when no wildlife scan is running.
        if !isScanningWildlife {
            await services.speciesID.purgeIdleRuntime()
        }
    }

    private func mergePersistedStagedDeletions(_ persisted: [StagedPhotoDeletionRecord]) {
        guard !hasLoadedPersistedStagedDeletions else { return }
        hasLoadedPersistedStagedDeletions = true
        guard !persisted.isEmpty else { return }
        if stagedPhotoDeletions.isEmpty {
            stagedPhotoDeletions = persisted
        } else {
            let existingIDs = Set(stagedPhotoDeletions.map(\.assetID))
            let missing = persisted.filter { !existingIDs.contains($0.assetID) }
            if !missing.isEmpty {
                stagedPhotoDeletions.append(contentsOf: missing)
            }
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
        let persistedStaged = await opened.loadStagedPhotoDeletions()
        mergePersistedStagedDeletions(persistedStaged)
        return opened
    }

    private var preferredWholeLibraryAlbum: LibraryAlbum? {
        photosAlbums.first(where: { $0.title == "All Photos" || $0.title == "Recents" })
            ?? photosAlbums.first
    }

    /// Asynchronously initializes live services, the WAL SQLite catalog, key monitor, and initial Photos albums.
    public func bootstrap() async {
        startMemoryWatchdogIfNeeded()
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
            let opened = try await services.catalogProvider()
            self.catalog = opened
            let persistedStaged = await opened.loadStagedPhotoDeletions()
            mergePersistedStagedDeletions(persistedStaged)
            if let count = try? await opened.classificationFeedbackCount() {
                self.savedFeedbackCount = count
            }
            let persistedMasters = await opened.loadAllMergedMasters()
            for record in persistedMasters {
                if linkedMergedMastersByGroupID[record.sourceGroupID] == nil {
                    linkedMergedMastersByGroupID[record.sourceGroupID] = record
                }
                if let exported = record.exportedAssetID,
                   !exported.isEmpty,
                   linkedMergedMastersByExportedAssetID[exported] == nil {
                    linkedMergedMastersByExportedAssetID[exported] = record
                }
            }
        } catch {
            Self.logger.error("SidecarCatalog failed to open: \(error.localizedDescription)")
            self.presentPersistenceError("Catalog unavailable (favorites and metadata won't persist across restarts): \(error.localizedDescription)")
        }

        self.modelPackStatus = await services.speciesID.modelPackStatus()
        if self.modelPackStatus.isReady {
            // Pre-warm the 4-part Apple Neural Engine encoder & 36,059-species bank off the main actor
            // so clicking Scan Wildlife starts classifying immediately without a 15-20s cold Core ML compile pause.
            let speciesService = self.services.speciesID
            speciesWarmupTask?.cancel()
            speciesWarmupTask = Task.detached(priority: .utility) {
                guard !Task.isCancelled else { return }
                let warmImg = MockKestrelServices.makePlaceholderImage(width: 64, height: 64, gray: 128)
                let warmAsset = PhotoAsset(
                    id: "__warmup__",
                    filename: "warmup.jpg",
                    origin: .localFile(URL(fileURLWithPath: "/tmp/warmup.jpg"))
                )
                _ = try? await speciesService.identifySpecies(for: warmAsset, preview: warmImg, neighborAssets: [])
            }
        }
        refreshPhotosAccessState()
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
        if let window = event.window,
           window.title == "Kestrel Help"
               || window.identifier?.rawValue == "kestrel-help" {
            return false
        }

        if showKeyboardShortcutsSheet {
            let mods = event.modifierFlags.intersection([.command, .control, .option])
            if mods.isEmpty,
               event.keyCode == 53
                   || event.characters == "?"
                   || event.charactersIgnoringModifiers == "?" {
                showKeyboardShortcutsSheet = false
                return true
            }
            return false
        }

        if showExportPopover
            || showWildlifeProgressPopover
            || showStagedTrashPopover
            || isAnyModalPopoverOpen
            || isSearchFieldFocused
            || InspectorSpeciesController.shared(for: self).isSpeciesPopoverPresented {
            return false
        }

        if let window = event.window {
            if window.attachedSheet != nil { return false }
            if window.parent != nil { return false }
            if window.level != .normal { return false }
            if window.className.contains("Popover") { return false }
            if window.title == "Settings"
                || window.identifier?.rawValue.contains("Settings") == true
                || window.title == "Kestrel Help"
                || window.identifier?.rawValue == "kestrel-help" {
                return false
            }
            if let responder = window.firstResponder,
               responder is NSText || responder is NSTextView {
                return false
            }
        }

        let shortcutMods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let lowerChar = event.charactersIgnoringModifiers?.lowercased()
        let isZKey = lowerChar == "z" || lowerChar == "\u{1a}" || (shortcutMods.contains(.control) && event.keyCode == 6)
        let isYKey = lowerChar == "y" || lowerChar == "\u{19}" || (shortcutMods == [.control] && event.keyCode == 16)

        // Ctrl+Z (`⌃Z`) and Command+Z (`⌘Z`) Undo (including VNC/SSH control-char `\u{1A}` and empty staged album).
        if (shortcutMods == [.control] || shortcutMods == [.command]) && isZKey {
            if undoManager.canUndo {
                undoManager.undo()
                return true
            }
            return false
        }

        // Ctrl+Shift+Z (`⇧⌃Z`), Ctrl+Y (`⌃Y`), and Command+Shift+Z (`⇧⌘Z`) Redo.
        if ((shortcutMods == [.control, .shift] || shortcutMods == [.command, .shift]) && isZKey)
            || (shortcutMods == [.control] && isYKey) {
            if undoManager.canRedo {
                undoManager.redo()
                return true
            }
            return false
        }

        // Bare `?` (or `⇧/`) toggles the Keyboard Shortcuts Cheat Sheet even on the empty welcome screen.
        if (shortcutMods.isEmpty || shortcutMods == [.shift]),
           event.characters == "?"
               || (shortcutMods == [.shift] && event.charactersIgnoringModifiers == "/") {
            toggleKeyboardShortcutsSheet()
            return true
        }

        // Shift+Command+Delete (`⇧⌘⌫` / `⇧⌘⌦`) commits all staged Apple Photos deletions
        // in a single macOS confirmation prompt.
        if (event.keyCode == 51 || event.keyCode == 117),
           shortcutMods == [.command, .shift],
           !stagedPhotoDeletions.isEmpty {
            triggerCommitStagedPhotoDeletions()
            return true
        }

        guard !assets.isEmpty else { return false }

        // Bare Delete (`⌫` = 51 / Forward Delete `⌦` = 117), Command+Delete (`⌘⌫`), and
        // Option+Delete (`⌥⌫` / `⌥⌦` keep only winner in multi-frame group) safe reversible deletion shortcuts.
        if event.keyCode == 51 || event.keyCode == 117 {
            let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
            if modifiers == [.option] {
                if workspaceMode == .loupe, (selectedGroup?.count ?? 0) > 1 {
                    if isCompareModeActive {
                        LoupeCompareController.shared(for: self).keepWinnerAndDeleteRest(
                            state: self,
                            confirmLocalTrash: confirmLocalTrashWithDialog
                        )
                    } else {
                        triggerKeepOnlySelectedInGroup(confirmLocalTrash: confirmLocalTrashWithDialog)
                    }
                    return true
                }
                return false
            }
            if modifiers.isEmpty || modifiers == [.command] {
                deleteSelectedPhotoOrGroup(confirmLocalTrash: confirmLocalTrashWithDialog)
                return true
            }
        }

        let cleanModifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if cleanModifiers == [.command],
           event.charactersIgnoringModifiers?.lowercased() == "a",
           workspaceMode == .gallery || workspaceMode == .loupe {
            selectAllVisibleInActiveWorkspace()
            return true
        }

        if cleanModifiers == [.shift],
           (event.keyCode == 123 || event.keyCode == 124 || event.keyCode == 125 || event.keyCode == 126) {
            let delta = (event.keyCode == 123 || event.keyCode == 126) ? -1 : 1
            if workspaceMode == .gallery {
                let visible = filteredGroups
                guard !visible.isEmpty else { return true }
                let currentFocusIdx = selectedGroupID.flatMap { id in
                    visible.firstIndex(where: { $0.id == id })
                } ?? 0
                let nextIdx = max(0, min(visible.count - 1, currentFocusIdx + delta))
                if groupSelectionAnchorID == nil {
                    groupSelectionAnchorID = selectedGroupID ?? visible[currentFocusIdx].id
                }
                handleGalleryGroupClick(visible[nextIdx], modifiers: [.shift])
                return true
            } else if workspaceMode == .loupe, (event.keyCode == 123 || event.keyCode == 124) {
                let items = displayedFilmstripAssets
                guard !items.isEmpty else { return true }
                let currentFocusIdx = selectedAssetID.flatMap { id in
                    items.firstIndex(where: { $0.id == id })
                } ?? 0
                let nextIdx = max(0, min(items.count - 1, currentFocusIdx + delta))
                if assetSelectionAnchorID == nil {
                    assetSelectionAnchorID = selectedAssetID ?? items[currentFocusIdx].id
                }
                handleFilmstripAssetClick(items[nextIdx], modifiers: [.shift])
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
                selectAdjacentAsset(offset: -1, isRapidScrub: event.isARepeat)
            }
            return true
        case 124: // Right Arrow
            if workspaceMode == .gallery {
                selectAdjacentGroup(offset: 1)
            } else {
                selectAdjacentAsset(offset: 1, isRapidScrub: event.isARepeat)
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
        case 53:  // Escape -> Exit Compare, dismiss Subject Highlight, collapse multi-selection, return from Loupe to Gallery, or clear Gallery filters/selection
            if isCompareModeActive {
                isCompareModeActive = false
                return true
            }
            if isSubjectHighlightActive {
                isSubjectHighlightActive = false
                return true
            }
            if workspaceMode == .loupe {
                if selectedFilmstripPhotoCount > 1 {
                    clearMultiSelection()
                    return true
                }
                workspaceMode = .gallery
                return true
            }
            if workspaceMode == .gallery {
                if selectedGalleryGroupCount > 1 {
                    clearMultiSelection()
                    return true
                }
                if groupFilter != .all
                    || speciesFilterLabel != nil
                    || speciesFamilyFilterLabel != nil
                    || insightsDrilldownFilter != nil
                    || !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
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
        case ".":
            toggleFavorite()
            return true
        case "f":
            guard cleanModifiers.isEmpty else { return false }
            toggleFavorite()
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

    private func resolvedSummaryCounts() -> (favorites: Int, hasMixedFormats: Bool) {
        _ = (assets.count, groups.count)
        if let cached = cachedSummaryCounts {
            return cached
        }
        var favorites = 0
        var sawRAW = false
        var sawStandard = false
        for item in assets {
            if item.isFavorite {
                favorites &+= 1
            }
            if item.metadata.isRAW {
                sawRAW = true
            } else {
                sawStandard = true
            }
        }
        let built = (
            favorites: favorites,
            hasMixedFormats: sawRAW && sawStandard
        )
        cachedSummaryCounts = built
        return built
    }

    /// Active window title (`"Kestrel"` when no source is open).
    public var windowTitle: String {
        activeSource?.displayTitle ?? "Kestrel"
    }

    /// Calm Apple Photos-style window subtitle (`"412 Photos · 68 Groups"`),
    /// omitting redundant filter counts already shown in the Sidebar.
    ///
    /// Note:
    ///   Follows Apple's Human Interface Guidelines (https://developer.apple.com/design/human-interface-guidelines)
    ///   for concise macOS window subtitles.
    public var windowSubtitle: String {
        if isLoadingSource { return "Scanning photos…" }
        _ = (assets.count, groups.count)
        guard !assets.isEmpty else { return "" }
        let photoText = "\(assets.count) \(assets.count == 1 ? "Photo" : "Photos")"
        if groups.count > 1 {
            return "\(photoText) · \(groups.count) Groups"
        }
        return photoText
    }

    /// Whether the active shoot mixes RAW and non-RAW images (`O(1)` memoized).
    public var hasMixedFormats: Bool {
        resolvedSummaryCounts().hasMixedFormats
    }

    /// Sorted unique wildlife species names discovered across the active shoot (powers sidebar `Wildlife` filter, memoized).
    public var discoveredSpeciesLabels: [String] {
        _ = (assets.count, speciesPredictions.count)
        if let cached = cachedDiscoveredSpeciesLabels {
            return cached
        }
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
        let sorted = names.sorted()
        cachedDiscoveredSpeciesLabels = sorted
        return sorted
    }

    /// Sorted unique wildlife taxonomic family names discovered across the active shoot (powers sidebar `Wildlife` filter, memoized).
    public var discoveredFamilyLabels: [String] {
        _ = (assets.count, speciesPredictions.count)
        if let cached = cachedDiscoveredFamilyLabels {
            return cached
        }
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
        let sorted = families.sorted()
        cachedDiscoveredFamilyLabels = sorted
        return sorted
    }

    /// Number of assets currently marked as favorite (`isFavorite == true`) in the active source (`O(1)` memoized).
    public var favoriteAssetCount: Int {
        resolvedSummaryCounts().favorites
    }

    /// Live group count for a smart `GroupFilter` row in the sidebar `Media Groups` section.
    ///
    /// Args:
    ///   filter: Smart collection filter to count against `groups`.
    ///
    /// Returns:
    ///   Number of `PhotoGroup` instances matching `filter`.
    public func groupCount(for filter: GroupFilter) -> Int {
        _ = (assets.count, groups.count)
        if let counts = cachedGroupCountsByFilter {
            return counts[filter] ?? 0
        }
        let lookup = assetsByIDSnapshot
        var favCount = 0
        var burstsCount = 0
        var stacksCount = 0
        var panosCount = 0
        var singlesCount = 0

        for grp in groups {
            switch grp.kind {
            case .burst: burstsCount += 1
            case .focusBracket: stacksCount += 1
            case .panorama: panosCount += 1
            case .single: singlesCount += 1
            }
            if grp.assetIDs.contains(where: { lookup[$0]?.isFavorite == true }) {
                favCount += 1
            }
        }

        let built: [GroupFilter: Int] = [
            .all: groups.count,
            .favorites: favCount,
            .bursts: burstsCount,
            .focusStacks: stacksCount,
            .panoramas: panosCount,
            .singles: singlesCount
        ]
        cachedGroupCountsByFilter = built
        return built[filter] ?? 0
    }

    /// Resets all active Media Group, Search, Wildlife Family/Species, and Insights drill-down filters.
    public func clearAllFilters() {
        groupFilter = .all
        searchQuery = ""
        speciesFilterLabel = nil
        speciesFamilyFilterLabel = nil
        insightsDrilldownFilter = nil
    }

    /// Whether the user is currently viewing a filtered subset or sub-album rather than the whole library.
    public var isViewingSubsetOfLibrary: Bool {
        if groupFilter != .all
            || speciesFilterLabel != nil
            || speciesFamilyFilterLabel != nil
            || insightsDrilldownFilter != nil
            || !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
        if case let .photosAlbum(album) = activeSource,
           album.title != "All Photos" && album.title != "Recents",
           photosAlbums.contains(where: { $0.title == "All Photos" || $0.title == "Recents" }) {
            return true
        }
        return false
    }

    /// Concise human-readable description of the active subset scope (e.g., `"RAW · Favorites"`, `"Search: \"bird\""`).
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
        let trimmedSearch = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedSearch.isEmpty {
            parts.append("Search: \"\(trimmedSearch)\"")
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

    /// Quick-filter suggestion chips (`Birds`, `Plants`, `Mammals`, `Favorites`, etc.) for the active library.
    public var searchSuggestionChips: [SearchSuggestionChip] {
        _ = (assets.count, groups.count, speciesPredictions.count)
        if let cached = cachedSuggestionChips {
            return cached
        }
        let built = PhotoSearchEngine.buildSuggestionChips(
            groups: groups,
            assetsByID: assetsByIDSnapshot,
            predictionsByAssetID: speciesPredictions
        )
        cachedSuggestionChips = built
        return built
    }

    /// Groups matching the active sidebar `groupFilter`, `searchQuery`, `speciesFamilyFilterLabel`, and `speciesFilterLabel`.
    private func groupsMatchingToolbarAndSpeciesFilters() -> [PhotoGroup] {
        if let cached = cachedToolbarAndSpeciesGroups {
            return cached
        }
        let lookup = assetsByIDSnapshot
        var base: [PhotoGroup]
        switch groupFilter {
        case .all:
            base = groups
        case .favorites:
            base = groups.filter { grp in
                grp.assetIDs.contains { lookup[$0]?.isFavorite == true }
            }
        case .bursts:
            base = groups.filter { $0.kind == .burst }
        case .focusStacks:
            base = groups.filter { $0.kind == .focusBracket }
        case .panoramas:
            base = groups.filter { $0.kind == .panorama }
        case .singles:
            base = groups.filter { $0.kind == .single }
        }

        if let family = speciesFamilyFilterLabel {
            base = base.filter { grp in
                grp.assetIDs.contains { assetID in
                    guard let asset = lookup[assetID] else { return false }
                    if asset.speciesFamily == family { return true }
                    if let pred = speciesPredictions[asset.id], pred.primary.isWildlife {
                        if pred.primary.familyName == family { return true }
                        if pred.primary.rank == .family {
                            let fam = pred.primary.scientificName.isEmpty ? pred.primary.commonName : pred.primary.scientificName
                            if fam == family { return true }
                        }
                    }
                    return false
                }
            }
        }

        if let species = speciesFilterLabel {
            base = base.filter { grp in
                grp.assetIDs.contains { assetID in
                    guard let asset = lookup[assetID] else { return false }
                    if asset.speciesLabel == species { return true }
                    if let pred = speciesPredictions[asset.id], pred.primary.isWildlife {
                        return pred.primary.commonName == species
                    }
                    return false
                }
            }
        }

        let trimmedSearch = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedSearch.isEmpty {
            base = PhotoSearchEngine.filterGroups(
                query: trimmedSearch,
                groups: base,
                assetsByID: lookup,
                predictionsByAssetID: speciesPredictions
            )
        }

        cachedToolbarAndSpeciesGroups = base
        return base
    }

    /// Updates the chronological display order used by the Gallery grid (`Oldest First` ↔ `Newest First`).
    ///
    /// Invalidates cached group lists and index maps so Shift-click range selection, arrow-key
    /// navigation, and directional thumbnail prefetch adapt immediately per Apple's Human Interface
    /// Guidelines (https://developer.apple.com/design/human-interface-guidelines).
    ///
    /// Args:
    ///   order: Desired `GallerySortOrder` for `filteredGroups`.
    public func setGallerySortOrder(_ order: GallerySortOrder) {
        guard gallerySortOrder != order else { return }
        gallerySortOrder = order
    }

    /// Toggles the Gallery grid display order between `.oldestFirst` and `.newestFirst`.
    ///
    /// Mirrors standard macOS collection sorting controls per Apple's Human Interface Guidelines
    /// (https://developer.apple.com/design/human-interface-guidelines).
    public func toggleGallerySortOrder() {
        setGallerySortOrder(gallerySortOrder == .oldestFirst ? .newestFirst : .oldestFirst)
    }

    /// Groups matching the active toolbar `groupFilter`, `searchQuery`, `speciesFilterLabel`, and `insightsDrilldownFilter`.
    public var filteredGroups: [PhotoGroup] {
        _ = (
            assets.count,
            groups.count,
            groupFilter,
            searchQuery,
            speciesFilterLabel,
            speciesFamilyFilterLabel,
            insightsDrilldownFilter,
            speciesPredictions.count,
            gallerySortOrder
        )
        if let cached = cachedFilteredGroups {
            return cached
        }
        var base = groupsMatchingToolbarAndSpeciesFilters()
        if let drill = insightsDrilldownFilter {
            base = base.filter { drill.matchingGroupIDs.contains($0.id) }
        }
        if gallerySortOrder == .newestFirst {
            base = Array(base.reversed())
        }
        cachedFilteredGroups = base
        return base
    }

    /// Aggregated `ShootInsightsSnapshot` computed dynamically over currently filtered groups (`O(1)` memoized).
    public var currentInsightsSnapshot: ShootInsightsSnapshot {
        _ = (
            assets.count,
            groups.count,
            groupFilter,
            searchQuery,
            speciesFilterLabel,
            speciesFamilyFilterLabel,
            speciesPredictions.count
        )
        if let cached = cachedInsightsSnapshot {
            return cached
        }
        let lookup = assetsByIDSnapshot
        let targetGroups = groupsMatchingToolbarAndSpeciesFilters()
        let built = ShootInsightsAggregator.aggregate(
            groups: targetGroups,
            assetsByID: lookup,
            predictionsByAssetID: speciesPredictions
        )
        cachedInsightsSnapshot = built
        return built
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

    /// Returns whether the given `PhotoGroup.id` is currently selected in `Gallery` mode,
    /// consulting multi-selection (`selectedGroupIDs`) when non-empty and falling back to `selectedGroupID`.
    ///
    /// Args:
    ///   groupID: Target `PhotoGroup.id` to test.
    ///
    /// Returns:
    ///   `true` if `groupID` is selected in the active gallery selection.
    public func isGroupSelected(_ groupID: String) -> Bool {
        if !selectedGroupIDs.isEmpty {
            return selectedGroupIDs.contains(groupID)
        }
        return selectedGroupID == groupID
    }

    /// Returns whether the given `PhotoAsset.id` is currently selected in `Loupe` / `FilmstripView`,
    /// consulting multi-selection (`selectedAssetIDs`) when non-empty and falling back to `selectedAssetID`.
    ///
    /// Args:
    ///   assetID: Target `PhotoAsset.id` to test.
    ///
    /// Returns:
    ///   `true` if `assetID` is selected in the active filmstrip selection.
    public func isAssetSelected(_ assetID: String) -> Bool {
        if !selectedAssetIDs.isEmpty {
            return selectedAssetIDs.contains(assetID)
        }
        return selectedAssetID == assetID
    }

    /// Ordered list of valid, currently selected `PhotoGroup.id` values, sorted by `filteredGroups`
    /// display order first and followed by any remaining valid selected groups in `groups` order.
    ///
    /// Returns:
    ///   Deduplicated valid `PhotoGroup.id` identifiers representing the active gallery selection.
    public var effectiveSelectedGroupIDs: [String] {
        let validMulti = selectedGroupIDs.filter { group(forID: $0) != nil }
        let rawSet: Set<String>
        if !validMulti.isEmpty {
            rawSet = validMulti
        } else if let gid = selectedGroupID, group(forID: gid) != nil {
            rawSet = [gid]
        } else {
            return []
        }

        var ordered: [String] = []
        ordered.reserveCapacity(rawSet.count)
        var seen = Set<String>()
        for grp in filteredGroups where rawSet.contains(grp.id) {
            if seen.insert(grp.id).inserted {
                ordered.append(grp.id)
            }
        }
        if ordered.count < rawSet.count {
            for grp in groups where rawSet.contains(grp.id) {
                if seen.insert(grp.id).inserted {
                    ordered.append(grp.id)
                }
            }
        }
        return ordered
    }

    /// Ordered list of valid, currently selected `PhotoAsset.id` values, sorted by `displayedFilmstripAssets`
    /// display order first and followed by any remaining valid selected assets in `assets` order.
    ///
    /// Returns:
    ///   Deduplicated valid `PhotoAsset.id` identifiers representing the active filmstrip selection.
    public var effectiveSelectedAssetIDs: [String] {
        let validMulti = selectedAssetIDs.filter { asset(forID: $0) != nil }
        let rawSet: Set<String>
        if !validMulti.isEmpty {
            rawSet = validMulti
        } else if let aid = selectedAssetID, asset(forID: aid) != nil {
            rawSet = [aid]
        } else {
            return []
        }

        var ordered: [String] = []
        ordered.reserveCapacity(rawSet.count)
        var seen = Set<String>()
        for item in displayedFilmstripAssets where rawSet.contains(item.id) {
            if seen.insert(item.id).inserted {
                ordered.append(item.id)
            }
        }
        if ordered.count < rawSet.count {
            for item in assets where rawSet.contains(item.id) {
                if seen.insert(item.id).inserted {
                    ordered.append(item.id)
                }
            }
        }
        return ordered
    }

    /// Flattened, deduplicated list of all `PhotoAsset.id` values contained across `effectiveSelectedGroupIDs`,
    /// preserving group and member order.
    ///
    /// Returns:
    ///   Ordered member `PhotoAsset.id` identifiers across all selected gallery groups.
    public var selectedGalleryPhotoAssetIDs: [String] {
        var result: [String] = []
        var seen = Set<String>()
        for groupID in effectiveSelectedGroupIDs {
            guard let grp = group(forID: groupID) else { continue }
            for assetID in grp.assetIDs where seen.insert(assetID).inserted {
                result.append(assetID)
            }
        }
        return result
    }

    /// Number of valid `PhotoGroup` tiles currently selected in `Gallery` mode (`O(|selectedGroupIDs|)`).
    public var selectedGalleryGroupCount: Int {
        _ = groups.count
        if !selectedGroupIDs.isEmpty {
            var count = 0
            for gid in selectedGroupIDs where groupIndexByID[gid] != nil {
                count &+= 1
            }
            if count > 0 {
                return count
            }
        }
        if let gid = selectedGroupID, groupIndexByID[gid] != nil {
            return 1
        }
        return 0
    }

    /// Number of valid `PhotoAsset` frames currently selected in `Loupe` / `FilmstripView` (`O(|selectedAssetIDs|)`).
    public var selectedFilmstripPhotoCount: Int {
        _ = assets.count
        if !selectedAssetIDs.isEmpty {
            var count = 0
            for aid in selectedAssetIDs where assetIndexByID[aid] != nil {
                count &+= 1
            }
            if count > 0 {
                return count
            }
        }
        if let aid = selectedAssetID, assetIndexByID[aid] != nil {
            return 1
        }
        return 0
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

    /// Returns the `O(1)` index of `id` inside `groups`, or `nil` when not present.
    ///
    /// Args:
    ///   id: Target `PhotoGroup.id` identifier.
    ///
    /// Returns:
    ///   Zero-based index in `groups`, or `nil` if no group matches `id`.
    public func groupIndex(forID id: String) -> Int? {
        _ = groups.count
        return groupIndexByID[id]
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

    /// Surfaces a quiet 4.5-second actionable completion capsule when a background Focus Stack or
    /// Panorama job finishes while the user is browsing another group or workspace mode.
    ///
    /// Args:
    ///   groupID: Completed `PhotoGroup.id`.
    ///   primaryAssetID: Optional primary member `PhotoAsset.id` fallback if group IDs re-partitioned.
    ///   message: Concise completion label (e.g., `"Merged 120 Slices"`).
    public func showCompletedMergeBanner(groupID: String, primaryAssetID: String?, message: String) {
        mergeBannerDismissTask?.cancel()
        let banner = CompletedMergeBanner(groupID: groupID, primaryAssetID: primaryAssetID, message: message)
        completedMergeBanner = banner
        mergeBannerDismissTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(4500))
            guard let self, !Task.isCancelled else { return }
            if self.completedMergeBanner?.id == banner.id {
                self.completedMergeBanner = nil
            }
        }
    }

    /// Dismisses any visible background-merge completion banner.
    public func dismissCompletedMergeBanner() {
        mergeBannerDismissTask?.cancel()
        mergeBannerDismissTask = nil
        completedMergeBanner = nil
    }

    /// Navigates directly to a running, queued, or completed Focus Stack / Panorama group in `Loupe`,
    /// clearing conflicting view filters if the target group is currently filtered out and unhiding its merged master.
    ///
    /// Args:
    ///   groupID: Target `PhotoGroup.id`.
    ///   primaryAssetID: Fallback member `PhotoAsset.id` used to locate the group if re-partitioned.
    public func jumpToMergedGroup(groupID: String, primaryAssetID: String?) {
        dismissCompletedMergeBanner()
        showWildlifeProgressPopover = false
        showBackgroundMergesPopover = false

        var resolvedGroup = group(forID: groupID)
        if resolvedGroup == nil, let primaryAssetID, let ownerID = owningGroupIDByAssetID[primaryAssetID] {
            resolvedGroup = group(forID: ownerID)
            // Re-associate cached result under the current owning group ID if needed.
            if ownerID != groupID {
                if let fs = focusStackResults[groupID], focusStackResults[ownerID] == nil {
                    storeFocusStackResult(fs, for: ownerID)
                }
                if let pano = panoramaResults[groupID], panoramaResults[ownerID] == nil {
                    storePanoramaResult(pano, for: ownerID)
                }
                if unsavedMergedGroupIDs.contains(groupID) {
                    unsavedMergedGroupIDs.insert(ownerID)
                }
                if let savedID = savedMasterIdentifierByGroupID[groupID],
                   savedMasterIdentifierByGroupID[ownerID] == nil {
                    savedMasterIdentifierByGroupID[ownerID] = savedID
                }
                if let linked = linkedMergedMastersByGroupID[groupID],
                   linkedMergedMastersByGroupID[ownerID] == nil {
                    linkedMergedMastersByGroupID[ownerID] = linked
                }
            }
        }

        guard let targetGroup = resolvedGroup else { return }
        if !filteredGroups.contains(where: { $0.id == targetGroup.id }) {
            clearAllFilters()
        }
        let workflow = ContextualWorkflowController.shared(for: self)
        workflow.hiddenMergedGroupIDs.remove(groupID)
        workflow.hiddenMergedGroupIDs.remove(targetGroup.id)
        if focusStackResults[targetGroup.id] != nil {
            workflow.focusPreviewMode = .result
        }
        isCompareModeActive = false
        resetViewportTransform()
        selectGroup(targetGroup)
        workspaceMode = .loupe
    }

    public func dismissError() {
        isErrorMessagePersistent = false
        errorMessage = nil
    }

    /// Refreshes `photosAccessState` from the underlying photo source service.
    public func refreshPhotosAccessState() {
        let updated = services.photoSource.currentAccessState()
        self.photosAccess = updated
        if updated != .limited {
            isLimitedAccessBannerDismissed = false
        }
    }

    /// Re-checks Photos authorization and loads or reloads albums if access is now readable.
    public func retryPhotosAccessCheck() {
        refreshPhotosAccessState()
        if photosAccessState.canRead {
            if !isErrorMessagePersistent {
                errorMessage = nil
            }
            Task {
                await refreshPhotosAlbums()
                if activeSource == nil, let preferred = preferredWholeLibraryAlbum {
                    openPhotosAlbum(preferred)
                } else if case let .photosAlbum(currentAlbum) = activeSource, assets.isEmpty {
                    openPhotosAlbum(currentAlbum)
                }
            }
        }
    }

    /// Opens macOS System Settings directly to Privacy & Security → Photos.
    public func openPhotosPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Photos") {
            NSWorkspace.shared.open(url)
        }
    }

    public func openSystemPhotosPrivacySettings() {
        openPhotosPrivacySettings()
    }

    // MARK: - Apple Photos & Local Folder Loading

    public func connectPhotosLibrary() async {
        let newAccess = await services.photoSource.requestAccess()
        self.photosAccess = newAccess
        if newAccess != .limited {
            isLimitedAccessBannerDismissed = false
        }
        if newAccess.canRead {
            if !isErrorMessagePersistent {
                errorMessage = nil
            }
            await refreshPhotosAlbums()
            if activeSource == nil, let preferred = preferredWholeLibraryAlbum {
                openPhotosAlbum(preferred)
            } else if case let .photosAlbum(currentAlbum) = activeSource, assets.isEmpty {
                openPhotosAlbum(currentAlbum)
            }
        } else if newAccess == .restricted {
            errorMessage = "Apple Photos access is restricted on this Mac by Screen Time or device management."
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

    /// Quietly refreshes `photosAlbums` in the background without changing the active source,
    /// assets, groups, selection, or presenting non-fatal error alerts.
    ///
    /// Note:
    ///   Aligned with Apple's Human Interface Guidelines
    ///   (https://developer.apple.com/design/human-interface-guidelines) so automatic `"Kestrel Masters"`
    ///   saves appear immediately in the Sidebar without interrupting browsing.
    public func refreshAlbumsQuietly() async {
        guard photosAccess.canRead else { return }
        do {
            let refreshed = try await services.photoSource.fetchAlbums()
            guard !Task.isCancelled else { return }
            photosAlbums = refreshed
        } catch is CancellationError {
            return
        } catch {
            Self.logger.debug("Quiet Photos album refresh failed: \(error.localizedDescription)")
        }
    }

    /// Loads all photos in the given Apple Photos `LibraryAlbum`, merging persisted `SidecarCatalog` triage
    /// and wildlife metadata asynchronously and streaming multi-signal group refinement off `@MainActor`.
    ///
    /// Args:
    ///   album: Target `LibraryAlbum` selected in the sidebar or opened on launch.
    public func openPhotosAlbum(_ album: LibraryAlbum) {
        let currentAccess = services.photoSource.currentAccessState()
        if currentAccess != .notDetermined {
            photosAccess = currentAccess
        }
        let resumeManualWildlifeScan = isScanningWildlife && activeWildlifeScanIsManual
        sourceGeneration &+= 1
        let gen = sourceGeneration
        sourceLoadTask?.cancel()

        activeSource = .photosAlbum(album)
        isFoldersSectionExpanded = false
        isLoadingSource = true
        if !isErrorMessagePersistent {
            errorMessage = nil
        }
        clearCurrentImages()

        let photoSource = services.photoSource
        sourceLoadTask = Task {
            do {
                var loaded = try await photoSource.fetchAlbumAssets(albumID: album.id, limit: 0)
                guard gen == self.sourceGeneration, !Task.isCancelled else { return }
                loaded = await self.mergeCatalogState(into: loaded)
                guard gen == self.sourceGeneration, !Task.isCancelled else { return }
                await self.applyLoadedAssets(loaded, generation: gen)
                if resumeManualWildlifeScan, gen == self.sourceGeneration, !Task.isCancelled {
                    self.scanUnscannedWildlife(automaticBackground: false)
                }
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

    /// Scans a local filesystem directory or SD card folder for RAW and standard images, merging persisted
    /// `SidecarCatalog` state and progressively refining bursts, focus brackets, and panoramas.
    ///
    /// Args:
    ///   url: Local directory `URL` to index.
    public func openFolder(_ url: URL) {
        if !recentFolders.contains(url) {
            recentFolders.insert(url, at: 0)
        }
        sourceGeneration &+= 1
        let gen = sourceGeneration
        sourceLoadTask?.cancel()

        activeSource = .localFolder(url)
        isPhotosSectionExpanded = false
        isFoldersSectionExpanded = true
        isLoadingSource = true
        if !isErrorMessagePersistent {
            errorMessage = nil
        }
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

    private func resolvedFlatNavigation() -> (ids: [String], indexByID: [String: Int]) {
        let visibleGroups = filteredGroups
        if let ids = cachedFlatAssetIDs, let indexByID = cachedFlatIndexByID {
            return (ids, indexByID)
        }
        let ids: [String] = !visibleGroups.isEmpty
            ? visibleGroups.flatMap(\.assetIDs)
            : assets.map(\.id)
        var indexMap: [String: Int] = [:]
        indexMap.reserveCapacity(ids.count)
        for (idx, assetID) in ids.enumerated() where indexMap[assetID] == nil {
            indexMap[assetID] = idx
        }
        cachedFlatAssetIDs = ids
        cachedFlatIndexByID = indexMap
        return (ids, indexMap)
    }

    private func resolvedFilteredGroupIndexMap(for visibleGroups: [PhotoGroup]) -> [String: Int] {
        if let existing = cachedFilteredGroupIndexByID {
            return existing
        }
        var map: [String: Int] = [:]
        map.reserveCapacity(visibleGroups.count)
        for (idx, grp) in visibleGroups.enumerated() where map[grp.id] == nil {
            map[grp.id] = idx
        }
        cachedFilteredGroupIndexByID = map
        return map
    }

    /// Selects `group` as the active `PhotoGroup` and focuses its primary keyframe asset.
    ///
    /// Args:
    ///   group: Target `PhotoGroup` to select, or `nil` to clear group selection.
    public func selectGroup(_ group: PhotoGroup?) {
        if !isUpdatingMultiSelectionInternally {
            selectedGroupIDs = group.map { [$0.id] } ?? []
            groupSelectionAnchorID = group?.id
        }
        selectedGroupID = group?.id
        if let targetID = group?.primaryAssetID {
            selectAsset(id: targetID, forceReload: false)
        }
    }

    /// Handles a mouse click or `⇧-Arrow` range extension on a `Gallery` group tile using standard
    /// macOS Finder / Apple Photos multi-selection semantics (`⌘-Click` disjoint toggle, `⇧-Click`
    /// contiguous range, `⇧⌘-Click` additive range, or plain click single selection).
    ///
    /// Args:
    ///   group: Clicked or keyboard-targeted `PhotoGroup`.
    ///   modifiers: Active `NSEvent.ModifierFlags` captured from the click or keyboard event.
    ///
    /// Note:
    ///   Follows Apple's Human Interface Guidelines (https://developer.apple.com/design/human-interface-guidelines)
    ///   for macOS collection multi-selection interactions.
    public func handleGalleryGroupClick(_ group: PhotoGroup, modifiers: NSEvent.ModifierFlags) {
        releaseTextFocusForCanvasNavigation()
        let cleanMods = modifiers.intersection([.command, .shift])

        if cleanMods.contains(.shift) {
            let visible = filteredGroups
            let anchorID = groupSelectionAnchorID ?? selectedGroupID ?? group.id
            if let aIdx = visible.firstIndex(where: { $0.id == anchorID }),
               let tIdx = visible.firstIndex(where: { $0.id == group.id }) {
                let rangeIDs = visible[min(aIdx, tIdx)...max(aIdx, tIdx)].map(\.id)
                isUpdatingMultiSelectionInternally = true
                defer { isUpdatingMultiSelectionInternally = false }
                if cleanMods.contains(.command) {
                    var base = selectedGroupIDs.isEmpty
                        ? (selectedGroupID.map { Set([$0]) } ?? [])
                        : selectedGroupIDs
                    base.formUnion(rangeIDs)
                    selectedGroupIDs = base
                } else {
                    selectedGroupIDs = Set(rangeIDs)
                }
                groupSelectionAnchorID = anchorID
                selectedGroupID = group.id
                if let primary = group.primaryAssetID {
                    selectAsset(id: primary, forceReload: false)
                }
                selectedAssetIDs = group.primaryAssetID.map { [$0] } ?? []
                assetSelectionAnchorID = group.primaryAssetID
                return
            }
            selectGroup(group)
            return
        }

        if cleanMods.contains(.command) {
            isUpdatingMultiSelectionInternally = true
            defer { isUpdatingMultiSelectionInternally = false }
            var current = selectedGroupIDs.isEmpty
                ? (selectedGroupID.map { Set([$0]) } ?? [])
                : selectedGroupIDs
            if current.contains(group.id) {
                current.remove(group.id)
                selectedGroupIDs = current
                if current.isEmpty {
                    selectedGroupID = nil
                    groupSelectionAnchorID = nil
                } else if selectedGroupID == group.id {
                    let surviving = filteredGroups.first(where: { current.contains($0.id) })
                        ?? current.compactMap { self.group(forID: $0) }.first
                    selectedGroupID = surviving?.id
                    groupSelectionAnchorID = surviving?.id
                    if let p = surviving?.primaryAssetID {
                        selectAsset(id: p, forceReload: false)
                        selectedAssetIDs = [p]
                        assetSelectionAnchorID = p
                    }
                } else if groupSelectionAnchorID == group.id {
                    groupSelectionAnchorID = selectedGroupID
                }
            } else {
                current.insert(group.id)
                selectedGroupIDs = current
                selectedGroupID = group.id
                groupSelectionAnchorID = group.id
                if let p = group.primaryAssetID {
                    selectAsset(id: p, forceReload: false)
                    selectedAssetIDs = [p]
                    assetSelectionAnchorID = p
                }
            }
            return
        }

        selectGroup(group)
    }

    /// Handles a mouse click or `⇧-Arrow` range extension on a `Loupe` / `FilmstripView` thumbnail using
    /// standard macOS Finder / Apple Photos multi-selection semantics (`⌘-Click` disjoint toggle keeping at
    /// least one active Loupe frame, `⇧-Click` contiguous range, `⇧⌘-Click` additive range, or plain click).
    ///
    /// Args:
    ///   asset: Clicked or keyboard-targeted `PhotoAsset`.
    ///   modifiers: Active `NSEvent.ModifierFlags` captured from the click or keyboard event.
    ///
    /// Note:
    ///   Follows Apple's Human Interface Guidelines (https://developer.apple.com/design/human-interface-guidelines)
    ///   for macOS filmstrip and detail-view selection behavior.
    public func handleFilmstripAssetClick(_ asset: PhotoAsset, modifiers: NSEvent.ModifierFlags) {
        releaseTextFocusForCanvasNavigation()
        let cleanMods = modifiers.intersection([.command, .shift])
        let items = displayedFilmstripAssets

        if cleanMods.contains(.shift) {
            let anchorID = assetSelectionAnchorID ?? selectedAssetID ?? asset.id
            if let aIdx = items.firstIndex(where: { $0.id == anchorID }),
               let tIdx = items.firstIndex(where: { $0.id == asset.id }) {
                let rangeIDs = items[min(aIdx, tIdx)...max(aIdx, tIdx)].map(\.id)
                isUpdatingMultiSelectionInternally = true
                defer { isUpdatingMultiSelectionInternally = false }
                if cleanMods.contains(.command) {
                    var base = selectedAssetIDs.isEmpty
                        ? (selectedAssetID.map { Set([$0]) } ?? [])
                        : selectedAssetIDs
                    base.formUnion(rangeIDs)
                    selectedAssetIDs = base
                } else {
                    selectedAssetIDs = Set(rangeIDs)
                }
                assetSelectionAnchorID = anchorID
                selectAsset(id: asset.id, forceReload: false)
                return
            }
            selectAsset(id: asset.id)
            return
        }

        if cleanMods.contains(.command) {
            isUpdatingMultiSelectionInternally = true
            defer { isUpdatingMultiSelectionInternally = false }
            var current = selectedAssetIDs.isEmpty
                ? (selectedAssetID.map { Set([$0]) } ?? [])
                : selectedAssetIDs
            if current.contains(asset.id) {
                if current.count > 1 {
                    current.remove(asset.id)
                    selectedAssetIDs = current
                    if selectedAssetID == asset.id {
                        let nextID = items.first(where: { current.contains($0.id) })?.id ?? current.first
                        if let nextID {
                            selectAsset(id: nextID, forceReload: false)
                        }
                    }
                    if assetSelectionAnchorID == asset.id {
                        assetSelectionAnchorID = selectedAssetID
                    }
                }
            } else {
                current.insert(asset.id)
                selectedAssetIDs = current
                assetSelectionAnchorID = asset.id
                selectAsset(id: asset.id, forceReload: false)
            }
            return
        }

        selectAsset(id: asset.id)
    }

    /// Selects all visible `PhotoGroup` tiles in `Gallery` mode or all visible `PhotoAsset` frames
    /// in `Loupe` mode (`⌘A`).
    ///
    /// Note:
    ///   Follows Apple's Human Interface Guidelines (https://developer.apple.com/design/human-interface-guidelines)
    ///   for the standard macOS Select All (`⌘A`) command.
    public func selectAllVisibleInActiveWorkspace() {
        switch workspaceMode {
        case .gallery:
            let visible = filteredGroups
            guard !visible.isEmpty else { return }
            isUpdatingMultiSelectionInternally = true
            defer { isUpdatingMultiSelectionInternally = false }
            selectedGroupIDs = Set(visible.map(\.id))
            if selectedGroupID == nil || !selectedGroupIDs.contains(selectedGroupID!) {
                selectedGroupID = visible[0].id
                groupSelectionAnchorID = visible[0].id
                if let p = visible[0].primaryAssetID {
                    selectAsset(id: p, forceReload: false)
                }
            } else if groupSelectionAnchorID == nil {
                groupSelectionAnchorID = selectedGroupID
            }
        case .loupe:
            let items = displayedFilmstripAssets
            guard !items.isEmpty else { return }
            isUpdatingMultiSelectionInternally = true
            defer { isUpdatingMultiSelectionInternally = false }
            selectedAssetIDs = Set(items.map(\.id))
            if selectedAssetID == nil || !selectedAssetIDs.contains(selectedAssetID!) {
                selectAsset(id: items[0].id, forceReload: false)
                assetSelectionAnchorID = items[0].id
            } else if assetSelectionAnchorID == nil {
                assetSelectionAnchorID = selectedAssetID
            }
        case .insights:
            break
        }
    }

    /// Clears gallery multi-selection in `Gallery` mode or collapses filmstrip multi-selection
    /// to the active Loupe photo in `Loupe` mode (`Esc`).
    ///
    /// Note:
    ///   Follows Apple's Human Interface Guidelines (https://developer.apple.com/design/human-interface-guidelines)
    ///   for dismissing multi-item selections with the Escape key.
    public func clearMultiSelection() {
        switch workspaceMode {
        case .gallery:
            selectedGroupID = nil
        case .loupe:
            selectedAssetIDs = selectedAssetID.map { [$0] } ?? []
            assetSelectionAnchorID = selectedAssetID
        case .insights:
            break
        }
    }

    public func selectAdjacentGroup(offset: Int) {
        let visibleGroups = filteredGroups
        guard !visibleGroups.isEmpty else { return }
        if offset != 0 {
            lastNavigationOffset = offset > 0 ? 1 : -1
        }
        let indexMap = resolvedFilteredGroupIndexMap(for: visibleGroups)
        guard let currentGroupID = selectedGroupID,
              let gIdx = indexMap[currentGroupID] else {
            selectGroup(visibleGroups[0])
            return
        }
        let nextIdx = max(0, min(visibleGroups.count - 1, gIdx + offset))
        if nextIdx != gIdx {
            selectGroup(visibleGroups[nextIdx])
        }
    }

    /// Selects the photo identified by `id`, synchronously probing `ImageRenderService.cachedFrame` for `< 20 µs`
    /// warm neighbor display, updating directional `±N` neighbor prefetching, and scheduling progressive decode in `Loupe`.
    ///
    /// Args:
    ///   id: Target `PhotoAsset.id` to display.
    ///   forceReload: When `true`, reloads the frame even if `selectedAssetID == id`.
    ///   isRapidScrub: When `true` (held arrow key `NSEvent.isARepeat`), displays Tier 1.5 scrub textures immediately
    ///     while debouncing heavy Tier 2 16-bit 4K RAW demosaicing until key repeat settles.
    public func selectAsset(id: String, forceReload: Bool = false, isRapidScrub: Bool = false) {
        if !isUpdatingMultiSelectionInternally {
            selectedAssetIDs = [id]
            assetSelectionAnchorID = id
        }
        guard forceReload || selectedAssetID != id else { return }
        let nav = resolvedFlatNavigation()
        if let prevID = selectedAssetID,
           prevID != id,
           let prevIdx = nav.indexByID[prevID],
           let newIdx = nav.indexByID[id],
           newIdx != prevIdx {
            lastNavigationOffset = newIdx > prevIdx ? 1 : -1
        }

        selectedAssetID = id
        if fullSensorUpgradeAssetID != id {
            cancelFullSensorUpgradeTask()
        }
        if workspaceMode == .loupe {
            releaseTextFocusForCanvasNavigation()
        }
        if let owningGroupID = owningGroupIDByAssetID[id],
           selectedGroupID != owningGroupID {
            selectedGroupID = owningGroupID
            if !isUpdatingMultiSelectionInternally {
                selectedGroupIDs = [owningGroupID]
                groupSelectionAnchorID = owningGroupID
            }
        }
        if !isCompareModeActive {
            resetViewportTransform()
        }

        // Synchronous < 20 µs GPU cache lookup in Loupe: display warm prefetched neighbor immediately,
        // or clear prior asset's rendered frame synchronously on cache miss so Photo A never lingers under Photo B.
        if workspaceMode == .loupe {
            if let targetAsset = asset(forID: id),
               let cached = services.imageRenderer.cachedFrame(for: targetAsset, minimumTier: .fastScrub) {
                activeFrame = cached
                activeFrameAssetID = id
                activeFallbackImage = nil
            } else {
                activeFrame = nil
                activeFrameAssetID = nil
                activeFallbackImage = thumbnails[id]
            }
        } else {
            activeFrame = nil
            activeFrameAssetID = nil
            activeFallbackImage = nil
        }
        downloadProgress = nil
        if !isErrorMessagePersistent {
            errorMessage = nil
        }

        let nextAsset = asset(forID: id)
        activeSubjectBoundingBox = resolvedSubjectBoundingBox(for: nextAsset)
        if isSubjectHighlightActive, let next = nextAsset {
            ensureSubjectBoundingBoxDetectedIfNeeded(for: next)
        }

        updateNeighborPrefetch(around: id, isRapidScrub: isRapidScrub)

        // Gallery / Insights Guard: do not retain activeFrame or run heavy 4K RAW decode outside Loupe.
        guard workspaceMode == .loupe else {
            cancelDecodeTask()
            cancelFullSensorUpgradeTask()
            return
        }

        loadFullResolution(
            for: id,
            fullSensorResolution: isCompareModeActive && zoomScale > 1.5,
            isRapidScrub: isRapidScrub
        )
        ensureSelectedGroupScoredIfNeeded()
    }

    private func loadSelectedAssetFrame() {
        guard let id = selectedAssetID else { return }
        if activeFrame == nil || activeFrameAssetID != id {
            if let targetAsset = asset(forID: id),
               let cached = services.imageRenderer.cachedFrame(for: targetAsset, minimumTier: .fastScrub) {
                activeFrame = cached
                activeFrameAssetID = id
                activeFallbackImage = nil
            } else {
                activeFrame = nil
                activeFrameAssetID = nil
                activeFallbackImage = thumbnails[id]
            }
        }
        if activeFrame == nil || activeFrameAssetID != id || (activeFrame?.tier ?? .thumbnail) < .working4K {
            loadFullResolution(
                for: id,
                fullSensorResolution: zoomScale > 1.5,
                isRapidScrub: false
            )
        }
        ensureSelectedGroupScoredIfNeeded()
        updateNeighborPrefetch(around: id, isRapidScrub: false)
    }

    private func updateNeighborPrefetch(around centerID: String, isRapidScrub: Bool) {
        guard let centerAsset = asset(forID: centerID) else { return }
        let nav = resolvedFlatNavigation()
        guard let i = nav.indexByID[centerID] else { return }
        let count = nav.ids.count
        let dir = lastNavigationOffset >= 0 ? 1 : -1

        let directionalOffsets = [dir, 2 * dir, 3 * dir, -dir, 4 * dir, -2 * dir]
        var directionalNeighbors: [PhotoAsset] = []
        directionalNeighbors.reserveCapacity(directionalOffsets.count)
        for delta in directionalOffsets {
            let idx = i + delta
            if idx >= 0 && idx < count, let neighbor = asset(forID: nav.ids[idx]) {
                directionalNeighbors.append(neighbor)
            }
        }

        var preheatAssets: [PhotoAsset] = [centerAsset]
        preheatAssets.reserveCapacity(17)
        for radius in 1...8 {
            let forwardIdx = i + radius * dir
            if forwardIdx >= 0 && forwardIdx < count, let fwd = asset(forID: nav.ids[forwardIdx]) {
                preheatAssets.append(fwd)
            }
            let backwardIdx = i - radius * dir
            if backwardIdx >= 0 && backwardIdx < count, let bwd = asset(forID: nav.ids[backwardIdx]) {
                preheatAssets.append(bwd)
            }
        }

        services.photoSource.updatePreheatWindow(
            focused: preheatAssets,
            targetPixelSize: workspaceMode == .gallery ? 360 : 1600
        )

        if workspaceMode == .loupe {
            services.imageRenderer.prefetchNeighbors(
                center: centerAsset,
                orderedNeighbors: directionalNeighbors,
                scrubPixelSize: 2048,
                promoteAdjacentTo4K: !isRapidScrub
            )
            for radius in 1...4 {
                let fwdIdx = i + radius * dir
                if fwdIdx >= 0 && fwdIdx < count, let fwd = asset(forID: nav.ids[fwdIdx]) {
                    requestThumbnailIfNeeded(for: fwd)
                }
                let bwdIdx = i - radius * dir
                if bwdIdx >= 0 && bwdIdx < count, let bwd = asset(forID: nav.ids[bwdIdx]) {
                    requestThumbnailIfNeeded(for: bwd)
                }
            }
        }
    }

    /// Steps selection forward or backward along the flattened visible photo list (or across unpinned challengers
    /// inside the active burst when `isCompareModeActive` is `true`).
    ///
    /// Args:
    ///   offset: Signed step delta (`1` for next photo, `-1` for previous photo).
    ///   isRapidScrub: Whether this step originated from an auto-repeating held arrow key (`NSEvent.isARepeat`).
    public func selectAdjacentAsset(offset: Int, isRapidScrub: Bool = false) {
        if offset != 0 {
            lastNavigationOffset = offset > 0 ? 1 : -1
        }

        if isCompareModeActive,
           let groupAssetIDs = selectedGroup?.assetIDs,
           groupAssetIDs.count > 1 {
            let pinnedID = compareCandidateAssetID.flatMap({ groupAssetIDs.contains($0) ? $0 : nil })
                ?? selectedGroup?.primaryAssetID
            let challengers = groupAssetIDs.filter { $0 != pinnedID }
            guard !challengers.isEmpty else { return }

            if challengers.count == 1 {
                let controller = LoupeCompareController.shared(for: self)
                if offset < 0 {
                    controller.winnerSide = .candidate
                } else if offset > 0 {
                    controller.winnerSide = .challenger
                }
                if selectedAssetID != challengers[0] {
                    selectAsset(id: challengers[0], isRapidScrub: isRapidScrub)
                }
                return
            }

            guard let currentID = selectedAssetID,
                  let idx = challengers.firstIndex(of: currentID) else {
                selectAsset(id: challengers[0], isRapidScrub: isRapidScrub)
                return
            }
            let nextIdx = max(0, min(challengers.count - 1, idx + offset))
            if nextIdx != idx {
                selectAsset(id: challengers[nextIdx], isRapidScrub: isRapidScrub)
            }
            return
        }

        let nav = resolvedFlatNavigation()
        guard !nav.ids.isEmpty else { return }

        guard let currentID = selectedAssetID,
              let idx = nav.indexByID[currentID] else {
            selectAsset(id: nav.ids[0], isRapidScrub: isRapidScrub)
            return
        }
        let nextIdx = max(0, min(nav.ids.count - 1, idx + offset))
        if nextIdx != idx {
            selectAsset(id: nav.ids[nextIdx], isRapidScrub: isRapidScrub)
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

        mutateAssetInPlace(at: idx) { $0.isFavorite = isFavorite }
        let asset = assets[idx]
        let exporter = services.exporter
        let gen = sourceGeneration
        let opToken = UUID()
        let previousTask = favoriteWriteTailsByAssetID[asset.id]

        showTransientHUD(isFavorite ? "Favorited" : "Unfavorited")

        favoriteWriteTokensByAssetID[asset.id] = opToken
        let nextTask = Task { @MainActor [weak self] in
            _ = await previousTask?.value
            guard let self else { return }
            defer {
                if self.favoriteWriteTokensByAssetID[asset.id] == opToken {
                    self.favoriteWriteTokensByAssetID.removeValue(forKey: asset.id)
                    self.favoriteWriteTailsByAssetID.removeValue(forKey: asset.id)
                }
            }

            do {
                let activeCatalog = try await self.resolveCatalog()
                try await activeCatalog.saveState(
                    assetID: asset.id,
                    pickState: asset.pickState,
                    sharpnessUpdate: .unchanged,
                    speciesUpdate: .unchanged,
                    favoriteUpdate: .set(isFavorite)
                )
            } catch is CancellationError {
                return
            } catch {
                Self.logger.error("Failed to save favorite state for \(asset.id): \(error.localizedDescription)")
                self.presentPersistenceError("Could not save Favorite state: \(error.localizedDescription)")
            }

            if case let .photoLibrary(localID) = asset.origin {
                do {
                    try await exporter.setApplePhotosFavorite(localIdentifier: localID, isFavorite: isFavorite)
                } catch is CancellationError {
                    return
                } catch {
                    Self.logger.error("Failed to sync Apple Photos favorite for \(localID): \(error.localizedDescription)")
                    if self.sourceGeneration == gen,
                       let current = self.asset(forID: asset.id),
                       current.isFavorite == isFavorite {
                        self.mutateAssetInPlace(id: asset.id) { $0.isFavorite = previousFavorite }
                    }
                    do {
                        let activeCatalog = try await self.resolveCatalog()
                        try await activeCatalog.saveState(
                            assetID: asset.id,
                            pickState: asset.pickState,
                            sharpnessUpdate: .unchanged,
                            speciesUpdate: .unchanged,
                            favoriteUpdate: .set(previousFavorite)
                        )
                    } catch {
                        Self.logger.error("Failed to roll back favorite state for \(asset.id): \(error.localizedDescription)")
                    }
                    self.presentPersistenceError("Could not sync Favorite with Apple Photos: \(error.localizedDescription)")
                }
            }
        }
        favoriteWriteTailsByAssetID[asset.id] = nextTask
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

    private struct StagedDeletionDeltaUndo {
        let removedAssets: [(index: Int, asset: PhotoAsset)]
        let previousGroupsByID: [String: (index: Int, group: PhotoGroup)]
        let orderedPreviousGroupIDs: [String] // Only for affected groups containing any deleted assetID
        let selectedGroupID: String?
        let selectedAssetID: String?
        let selectedGroupIDs: Set<String>
        let selectedAssetIDs: Set<String>
        let groupSelectionAnchorID: String?
        let assetSelectionAnchorID: String?
        let isCompareModeActive: Bool
        let compareCandidateAssetID: String?
    }

    private func captureStagedDeletionDelta(for deletedSet: Set<String>) -> StagedDeletionDeltaUndo {
        var removedAssets: [(index: Int, asset: PhotoAsset)] = []
        removedAssets.reserveCapacity(deletedSet.count)
        var capturedAssetIDs = Set<String>()
        for id in deletedSet {
            if let idx = assetIndexByID[id],
               assets.indices.contains(idx),
               assets[idx].id == id {
                removedAssets.append((index: idx, asset: assets[idx]))
                capturedAssetIDs.insert(id)
            }
        }
        if capturedAssetIDs.count < deletedSet.count {
            for (idx, item) in assets.enumerated()
            where deletedSet.contains(item.id) && !capturedAssetIDs.contains(item.id) {
                removedAssets.append((index: idx, asset: item))
                capturedAssetIDs.insert(item.id)
            }
        }
        removedAssets.sort { $0.index < $1.index }

        var affectedGroupEntries: [(index: Int, group: PhotoGroup)] = []
        var seenGroupIDs = Set<String>()
        for (_, removedAsset) in removedAssets {
            if let gid = owningGroupIDByAssetID[removedAsset.id],
               seenGroupIDs.insert(gid).inserted,
               let gIdx = groupIndexByID[gid],
               groups.indices.contains(gIdx),
               groups[gIdx].id == gid {
                affectedGroupEntries.append((index: gIdx, group: groups[gIdx]))
            }
        }
        affectedGroupEntries.sort { $0.index < $1.index }

        var previousGroupsByID: [String: (index: Int, group: PhotoGroup)] = [:]
        previousGroupsByID.reserveCapacity(affectedGroupEntries.count)
        var orderedPreviousGroupIDs: [String] = []
        orderedPreviousGroupIDs.reserveCapacity(affectedGroupEntries.count)
        for entry in affectedGroupEntries {
            previousGroupsByID[entry.group.id] = entry
            orderedPreviousGroupIDs.append(entry.group.id)
        }

        return StagedDeletionDeltaUndo(
            removedAssets: removedAssets,
            previousGroupsByID: previousGroupsByID,
            orderedPreviousGroupIDs: orderedPreviousGroupIDs,
            selectedGroupID: selectedGroupID,
            selectedAssetID: selectedAssetID,
            selectedGroupIDs: selectedGroupIDs,
            selectedAssetIDs: selectedAssetIDs,
            groupSelectionAnchorID: groupSelectionAnchorID,
            assetSelectionAnchorID: assetSelectionAnchorID,
            isCompareModeActive: isCompareModeActive,
            compareCandidateAssetID: compareCandidateAssetID
        )
    }

    private func computeSurvivingNeighbors(excluding deletedSet: Set<String>) -> (groupID: String?, assetID: String?) {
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
        return (nextNeighborGroupID, nextNeighborAssetID)
    }

    private func pruneDeletedAssetsFromMemory(
        deletedSet: Set<String>,
        nextNeighborGroupID: String?,
        nextNeighborAssetID: String?
    ) {
        let deletedIDs = Array(deletedSet)
        var removals: [String: SpeciesPrediction?] = [:]
        for id in deletedIDs {
            thumbnailTasks[id]?.cancel()
            thumbnailTasks.removeValue(forKey: id)
            thumbnailUpgradeTasks[id]?.cancel()
            thumbnailUpgradeTasks.removeValue(forKey: id)
            stagedCompletedThumbnails.removeValue(forKey: id)
            crispThumbnailAssetIDs.remove(id)
            thumbnails.removeValue(forKey: id)
            if speciesPredictions[id] != nil {
                removals[id] = nil
            }
        }
        if !removals.isEmpty {
            applySpeciesPredictionUpdates(removals)
        }
        thumbnailLRUOrder.removeAll { deletedSet.contains($0) }
        pendingThumbnailQueue.removeAll { deletedSet.contains($0.id) }
        pendingThumbnailUpgradeQueue.removeAll { deletedSet.contains($0.id) }

        if let activeID = activeFrameAssetID, deletedSet.contains(activeID) {
            cancelDecodeTask()
            activeFrame = nil
            activeFrameAssetID = nil
            activeFallbackImage = nil
        }
        if let upgradeID = fullSensorUpgradeAssetID, deletedSet.contains(upgradeID) {
            cancelFullSensorUpgradeTask()
        }

        for grp in groups where grp.assetIDs.contains(where: { deletedSet.contains($0) }) {
            focusStackResults.removeValue(forKey: grp.id)
            panoramaResults.removeValue(forKey: grp.id)
            unsavedMergedGroupIDs.remove(grp.id)
            savedMasterIdentifierByGroupID.removeValue(forKey: grp.id)
            if var excluded = excludedFocusSliceIDs[grp.id] {
                excluded.subtract(deletedSet)
                excludedFocusSliceIDs[grp.id] = excluded.isEmpty ? nil : excluded
            }
        }

        assets = assets.filter { !deletedSet.contains($0.id) }

        var affectedLockedAssetIDs: [String] = deletedIDs
        var nextGroups: [PhotoGroup] = []
        nextGroups.reserveCapacity(groups.count)
        for var grp in groups {
            if grp.assetIDs.contains(where: { deletedSet.contains($0) }) {
                grp.assetIDs.removeAll { deletedSet.contains($0) }
                if grp.assetIDs.isEmpty {
                    continue
                }
                affectedLockedAssetIDs.append(contentsOf: grp.assetIDs)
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
        recordUserGroupMutation(forAssetIDs: affectedLockedAssetIDs)
        setGroupsAsSystemUpdate(sanitizeGroupsAgainstLiveAssets(nextGroups))

        selectedAssetIDs.subtract(deletedSet)
        let survivingGroupIDSet = Set(groups.map(\.id))
        selectedGroupIDs.formIntersection(survivingGroupIDSet)
        if let anchor = assetSelectionAnchorID, deletedSet.contains(anchor) {
            assetSelectionAnchorID = nil
        }
        if let gAnchor = groupSelectionAnchorID, !survivingGroupIDSet.contains(gAnchor) {
            groupSelectionAnchorID = nil
        }

        if let cand = compareCandidateAssetID, deletedSet.contains(cand) {
            compareCandidateAssetID = nil
        }

        if assets.isEmpty {
            selectedGroupID = nil
            selectedAssetID = nil
            selectedGroupIDs.removeAll()
            groupSelectionAnchorID = nil
            selectedAssetIDs.removeAll()
            assetSelectionAnchorID = nil
            isCompareModeActive = false
        } else if workspaceMode == .gallery {
            if selectedGroupID != nil || !selectedGroupIDs.isEmpty {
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
    }

    private func stageApplePhotosDeletionsInMemory(
        photoTargets: [PhotoAsset],
        registerUndo: Bool = true
    ) -> [StagedPhotoDeletionRecord] {
        guard !photoTargets.isEmpty else { return [] }

        let deletedSet = Set(photoTargets.map(\.id))
        let priorDelta = captureStagedDeletionDelta(for: deletedSet)
        let neighbors = computeSurvivingNeighbors(excluding: deletedSet)
        let activeAlbumID: String?
        if case let .photosAlbum(album) = activeSource {
            activeAlbumID = album.id
        } else {
            activeAlbumID = nil
        }

        let now = Date()
        var records: [StagedPhotoDeletionRecord] = []
        records.reserveCapacity(photoTargets.count)
        for asset in photoTargets {
            guard case let .photoLibrary(localID) = asset.origin else { continue }
            stagedAssetSnapshotsByID[asset.id] = asset
            if let activeAlbumID {
                stagedAssetSourceAlbumIDByID[asset.id] = activeAlbumID
            }
            records.append(
                StagedPhotoDeletionRecord(
                    assetID: asset.id,
                    localIdentifier: localID,
                    filename: asset.filename,
                    stagedAt: now
                )
            )
        }
        guard !records.isEmpty else { return [] }

        let newIDSet = Set(records.map(\.assetID))
        stagedPhotoDeletions = records + stagedPhotoDeletions.filter { !newIDSet.contains($0.assetID) }

        pruneDeletedAssetsFromMemory(
            deletedSet: deletedSet,
            nextNeighborGroupID: neighbors.groupID,
            nextNeighborAssetID: neighbors.assetID
        )

        if registerUndo {
            let capturedEpoch = deletionSessionEpoch
            undoManager.setActionName("Stage Delete")
            undoManager.registerUndo(withTarget: self) { target in
                target.undoStagedPhotoDeletion(
                    records: records,
                    stagedTargets: photoTargets,
                    priorDelta: priorDelta,
                    sessionEpoch: capturedEpoch
                )
            }
        }

        return records
    }

    private func undoStagedPhotoDeletion(
        records: [StagedPhotoDeletionRecord],
        stagedTargets: [PhotoAsset],
        priorDelta: StagedDeletionDeltaUndo,
        sessionEpoch: Int
    ) {
        guard sessionEpoch == deletionSessionEpoch else { return }

        let stagedIDs = records.map(\.assetID)
        let stagedIDSet = Set(stagedIDs)

        stagedPhotoDeletions.removeAll { stagedIDSet.contains($0.assetID) }
        if stagedPhotoDeletions.isEmpty {
            showStagedTrashPopover = false
        }

        Task { [weak self] in
            guard let self else { return }
            do {
                let activeCatalog = try await self.resolveCatalog()
                try await activeCatalog.removeStagedPhotoDeletions(assetIDs: stagedIDs)
            } catch is CancellationError {
                return
            } catch {
                Self.logger.error("Failed removing undone staged deletions from catalog: \(error.localizedDescription)")
                self.presentPersistenceError("Could not update staged trash in catalog: \(error.localizedDescription)")
            }
        }

        // O(N + k) single-pass delta asset restoration at original ascending indices.
        var presentAssetIDs = Set(assetIndexByID.keys)
        var assetsToInsert: [(index: Int, asset: PhotoAsset)] = []
        assetsToInsert.reserveCapacity(priorDelta.removedAssets.count)
        for entry in priorDelta.removedAssets {
            let restored = stagedAssetSnapshotsByID[entry.asset.id] ?? entry.asset
            guard presentAssetIDs.insert(restored.id).inserted else { continue }
            assetsToInsert.append((index: max(0, entry.index), asset: restored))
        }
        if !assetsToInsert.isEmpty {
            var mergedAssets: [PhotoAsset] = []
            mergedAssets.reserveCapacity(assets.count + assetsToInsert.count)
            var existingCursor = 0
            for entry in assetsToInsert {
                while mergedAssets.count < entry.index && existingCursor < assets.count {
                    mergedAssets.append(assets[existingCursor])
                    existingCursor += 1
                }
                mergedAssets.append(entry.asset)
            }
            if existingCursor < assets.count {
                mergedAssets.append(contentsOf: assets[existingCursor...])
            }
            assets = mergedAssets
        }

        let remainingStagedIDs = Set(stagedPhotoDeletions.map(\.assetID))
        for id in stagedIDs where !remainingStagedIDs.contains(id) {
            stagedAssetSnapshotsByID.removeValue(forKey: id)
            stagedAssetSourceAlbumIDByID.removeValue(forKey: id)
        }

        // O(G + k) delta group restoration using Set and dictionary lookups instead of nested scans.
        var restoredEntries: [(index: Int, group: PhotoGroup)] = []
        restoredEntries.reserveCapacity(priorDelta.orderedPreviousGroupIDs.count)
        var restoredGroupsByID: [String: PhotoGroup] = [:]
        restoredGroupsByID.reserveCapacity(priorDelta.orderedPreviousGroupIDs.count)
        var restoredMemberIDs = Set<String>()
        var restoredLockedAssetIDs: [String] = []

        for gid in priorDelta.orderedPreviousGroupIDs {
            guard let entry = priorDelta.previousGroupsByID[gid] else { continue }
            var restoredGroup = entry.group
            restoredGroup.assetIDs = restoredGroup.assetIDs.filter { id in
                assetIndexByID[id] != nil && !remainingStagedIDs.contains(id)
            }
            guard !restoredGroup.assetIDs.isEmpty else { continue }
            restoredEntries.append((index: max(0, entry.index), group: restoredGroup))
            restoredGroupsByID[restoredGroup.id] = restoredGroup
            restoredMemberIDs.formUnion(restoredGroup.assetIDs)
            restoredLockedAssetIDs.append(contentsOf: restoredGroup.assetIDs)
        }

        var existingUpdatedGroups: [PhotoGroup] = []
        existingUpdatedGroups.reserveCapacity(groups.count)
        var replacedGroupIDs = Set<String>()
        for var grp in groups {
            if let replacement = restoredGroupsByID[grp.id] {
                existingUpdatedGroups.append(replacement)
                replacedGroupIDs.insert(replacement.id)
            } else {
                if !restoredMemberIDs.isEmpty,
                   grp.assetIDs.contains(where: { restoredMemberIDs.contains($0) }) {
                    grp.assetIDs.removeAll { restoredMemberIDs.contains($0) }
                }
                if !grp.assetIDs.isEmpty {
                    existingUpdatedGroups.append(grp)
                }
            }
        }

        let groupsToInsert = restoredEntries.filter { !replacedGroupIDs.contains($0.group.id) }
        let nextGroups: [PhotoGroup]
        if groupsToInsert.isEmpty {
            nextGroups = existingUpdatedGroups
        } else {
            var mergedGroups: [PhotoGroup] = []
            mergedGroups.reserveCapacity(existingUpdatedGroups.count + groupsToInsert.count)
            var existingCursor = 0
            for entry in groupsToInsert {
                while mergedGroups.count < entry.index && existingCursor < existingUpdatedGroups.count {
                    mergedGroups.append(existingUpdatedGroups[existingCursor])
                    existingCursor += 1
                }
                mergedGroups.append(entry.group)
            }
            if existingCursor < existingUpdatedGroups.count {
                mergedGroups.append(contentsOf: existingUpdatedGroups[existingCursor...])
            }
            nextGroups = mergedGroups
        }

        if !restoredLockedAssetIDs.isEmpty {
            recordUserGroupMutation(forAssetIDs: restoredLockedAssetIDs)
        }
        setGroupsAsSystemUpdate(sanitizeGroupsAgainstLiveAssets(nextGroups))

        isUpdatingMultiSelectionInternally = true
        selectedGroupID = priorDelta.selectedGroupID
        selectedAssetID = priorDelta.selectedAssetID
        selectedGroupIDs = priorDelta.selectedGroupIDs
        selectedAssetIDs = priorDelta.selectedAssetIDs
        groupSelectionAnchorID = priorDelta.groupSelectionAnchorID
        assetSelectionAnchorID = priorDelta.assetSelectionAnchorID
        isUpdatingMultiSelectionInternally = false
        isCompareModeActive = priorDelta.isCompareModeActive
        compareCandidateAssetID = priorDelta.compareCandidateAssetID

        if workspaceMode == .loupe, let restoredAssetID = priorDelta.selectedAssetID {
            if let targetAsset = asset(forID: restoredAssetID),
               let cached = services.imageRenderer.cachedFrame(for: targetAsset, minimumTier: .fastScrub) {
                activeFrame = cached
                activeFrameAssetID = restoredAssetID
                activeFallbackImage = nil
            } else {
                activeFrame = nil
                activeFrameAssetID = nil
                activeFallbackImage = thumbnails[restoredAssetID]
            }
            loadFullResolution(
                for: restoredAssetID,
                fullSensorResolution: zoomScale > 1.5,
                isRapidScrub: false
            )
        }

        let capturedEpoch = deletionSessionEpoch
        undoManager.setActionName("Stage Delete")
        undoManager.registerUndo(withTarget: self) { target in
            target.redoStagedPhotoDeletion(stagedTargets: stagedTargets, sessionEpoch: capturedEpoch)
        }

        let noun = records.count == 1 ? "Photo" : "Photos"
        showTransientHUD("Undid Delete (\(records.count) \(noun))")
    }

    private func redoStagedPhotoDeletion(stagedTargets: [PhotoAsset], sessionEpoch: Int) {
        guard sessionEpoch == deletionSessionEpoch else { return }

        let liveTargets = stagedTargets.compactMap { asset(forID: $0.id) ?? stagedAssetSnapshotsByID[$0.id] }
        let targetsToStage = liveTargets.isEmpty ? stagedTargets : liveTargets
        let records = stageApplePhotosDeletionsInMemory(
            photoTargets: targetsToStage,
            registerUndo: true
        )
        guard !records.isEmpty else { return }

        Task { [weak self] in
            guard let self else { return }
            do {
                let activeCatalog = try await self.resolveCatalog()
                try await activeCatalog.addStagedPhotoDeletions(records)
            } catch is CancellationError {
                return
            } catch {
                Self.logger.error("Failed persisting redone staged deletions: \(error.localizedDescription)")
                self.presentPersistenceError("Could not persist staged trash in catalog: \(error.localizedDescription)")
            }
        }

        let noun = records.count == 1 ? "Photo" : "Photos"
        showTransientHUD("Staged \(records.count) \(noun) for Trash (⌘Z / ⌃Z to Undo)")
    }

    /// Safely deletes or stages the given asset IDs (staging Apple Photos assets with zero popups when
    /// `stageApplePhotosDeletions` is enabled, or moving local files to macOS Trash and Apple Photos assets
    /// to Recently Deleted) and prunes in-memory groups, caches, and `SidecarCatalog` rows.
    ///
    /// Args:
    ///   ids: Target `PhotoAsset.id` identifiers to delete or stage.
    ///   confirmLocalTrash: When `true`, presents a native macOS `NSAlert` confirmation before trashing local files.
    ///   bypassPhotoStaging: When `true`, immediately invokes Apple Photos deletion even when
    ///     `stageApplePhotosDeletions` is enabled.
    ///
    /// Returns:
    ///   Number of assets deleted or staged (`0` if cancelled or empty).
    ///
    /// Note:
    ///   Follows Apple's Human Interface Guidelines (https://developer.apple.com/design/human-interface-guidelines)
    ///   for reversible destructive operations using Finder Trash, staged single-batch confirmation,
    ///   full Undo/Redo, and Apple Photos Recently Deleted.
    @discardableResult
    public func deleteAssets(
        ids: [String],
        confirmLocalTrash: Bool = true,
        bypassPhotoStaging: Bool = false
    ) async -> Int {
        var seen = Set<String>()
        let uniqueIDs = ids.filter { !inFlightDeletionAssetIDs.contains($0) && seen.insert($0).inserted }
        let targets = uniqueIDs.compactMap { asset(forID: $0) }
        guard !targets.isEmpty else { return 0 }

        let targetIDSet = Set(targets.map(\.id))
        inFlightDeletionAssetIDs.formUnion(targetIDSet)
        defer { inFlightDeletionAssetIDs.subtract(targetIDSet) }

        var photoTargets: [PhotoAsset] = []
        var localTargets: [PhotoAsset] = []
        for item in targets {
            switch item.origin {
            case .photoLibrary:
                photoTargets.append(item)
            case .localFile:
                localTargets.append(item)
            }
        }

        let shouldStagePhotos = stageApplePhotosDeletions && !bypassPhotoStaging && !photoTargets.isEmpty

        // 100% pure Apple Photos instant 0-popup staged deletion with full ⌘Z / ⌃Z Undo/Redo.
        if shouldStagePhotos && localTargets.isEmpty {
            let records = stageApplePhotosDeletionsInMemory(photoTargets: photoTargets)
            guard !records.isEmpty else { return 0 }
            do {
                let activeCatalog = try await resolveCatalog()
                try await activeCatalog.addStagedPhotoDeletions(records)
            } catch is CancellationError {
                return photoTargets.count
            } catch {
                Self.logger.error("Failed persisting staged photo deletions: \(error.localizedDescription)")
                presentPersistenceError("Could not persist staged deletions to catalog: \(error.localizedDescription)")
            }
            let noun = photoTargets.count == 1 ? "Photo" : "Photos"
            showTransientHUD("Staged \(photoTargets.count) \(noun) for Trash (⌘Z / ⌃Z to Undo)")
            return photoTargets.count
        }

        if !localTargets.isEmpty && confirmLocalTrash {
            let promptCount = shouldStagePhotos ? localTargets.count : targets.count
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = promptCount == 1
                ? "Move 1 Photo to Trash?"
                : "Move \(promptCount) Photos to Trash?"
            alert.informativeText = "Files will be moved to the macOS Trash and can be restored from Finder."
            alert.addButton(withTitle: "Move to Trash")
            alert.addButton(withTitle: "Cancel")
            if alert.runModal() != .alertFirstButtonReturn {
                return 0
            }
        }

        // Mixed case: confirm/trash local files via Finder Trash and stage Apple Photos without calling PhotoKit delete.
        if shouldStagePhotos && !localTargets.isEmpty {
            let localDeletedSet = Set(localTargets.map(\.id))
            let localNeighbors = computeSurvivingNeighbors(excluding: localDeletedSet)
            let localDeletedCount: Int
            do {
                localDeletedCount = try await services.exporter.deleteAssets(localTargets)
            } catch is CancellationError {
                return 0
            } catch {
                Self.logger.error("Delete local assets failed: \(error.localizedDescription)")
                presentPersistenceError("Could not delete photos: \(error.localizedDescription)")
                return 0
            }
            if localDeletedCount > 0 {
                do {
                    let activeCatalog = try await resolveCatalog()
                    try await activeCatalog.removeStates(for: Array(localDeletedSet))
                } catch is CancellationError {
                    // Best effort cleanup; files were already trashed.
                } catch {
                    Self.logger.error("Failed removing deleted local states from catalog: \(error.localizedDescription)")
                    presentPersistenceError("Could not clean up deleted metadata in catalog: \(error.localizedDescription)")
                }
                pruneDeletedAssetsFromMemory(
                    deletedSet: localDeletedSet,
                    nextNeighborGroupID: localNeighbors.groupID,
                    nextNeighborAssetID: localNeighbors.assetID
                )
            }
            let livePhotoTargets = photoTargets.compactMap { asset(forID: $0.id) ?? $0 }
            let stagedRecords = stageApplePhotosDeletionsInMemory(photoTargets: livePhotoTargets)
            if !stagedRecords.isEmpty {
                do {
                    let activeCatalog = try await resolveCatalog()
                    try await activeCatalog.addStagedPhotoDeletions(stagedRecords)
                } catch is CancellationError {
                    // Non-fatal
                } catch {
                    Self.logger.error("Failed persisting mixed staged photo deletions: \(error.localizedDescription)")
                    presentPersistenceError("Could not persist staged deletions to catalog: \(error.localizedDescription)")
                }
            }
            let total = localDeletedCount + stagedRecords.count
            if total > 0 {
                showTransientHUD("Moved \(localDeletedCount) to Trash · Staged \(stagedRecords.count) for Trash")
            }
            return total
        }

        let deletedSet = Set(targets.map(\.id))
        let deletedIDs = Array(deletedSet)
        let neighbors = computeSurvivingNeighbors(excluding: deletedSet)

        let deletedCount: Int
        do {
            deletedCount = try await services.exporter.deleteAssets(targets)
        } catch is CancellationError {
            return 0
        } catch {
            Self.logger.error("Delete assets failed: \(error.localizedDescription)")
            presentPersistenceError("Could not delete photos: \(error.localizedDescription)")
            return 0
        }
        guard deletedCount > 0 else { return 0 }

        do {
            let activeCatalog = try await resolveCatalog()
            try await activeCatalog.removeStates(for: deletedIDs)
        } catch is CancellationError {
            // Non-fatal
        } catch {
            Self.logger.error("Failed removing deleted asset states from catalog: \(error.localizedDescription)")
            presentPersistenceError("Could not clean up deleted metadata in catalog: \(error.localizedDescription)")
        }
        pruneDeletedAssetsFromMemory(
            deletedSet: deletedSet,
            nextNeighborGroupID: neighbors.groupID,
            nextNeighborAssetID: neighbors.assetID
        )

        let noun = deletedCount == 1 ? "Photo" : "Photos"
        if !photoTargets.isEmpty && localTargets.isEmpty {
            showTransientHUD("Moved \(deletedCount) \(noun) to Recently Deleted")
        } else {
            showTransientHUD("Moved \(deletedCount) \(noun) to Trash")
        }
        return deletedCount
    }

    /// Commits every staged Apple Photos deletion in one single macOS Photos confirmation prompt.
    ///
    /// Returns:
    ///   Number of staged photos moved to Apple Photos Recently Deleted (`0` if cancelled, empty, or already committing).
    ///
    /// Note:
    ///   Follows Apple's Human Interface Guidelines (https://developer.apple.com/design/human-interface-guidelines)
    ///   for batch reversible deletion: declining the macOS prompt leaves `stagedPhotoDeletions` intact so
    ///   zero culling work is lost.
    @discardableResult
    public func commitStagedPhotoDeletions() async -> Int {
        guard !stagedPhotoDeletions.isEmpty, !isCommittingStagedDeletions else { return 0 }
        let recordsToCommit = stagedPhotoDeletions.filter { !inFlightDeletionAssetIDs.contains($0.assetID) }
        guard !recordsToCommit.isEmpty else { return 0 }

        let commitIDSet = Set(recordsToCommit.map(\.assetID))
        inFlightDeletionAssetIDs.formUnion(commitIDSet)
        isCommittingStagedDeletions = true
        defer {
            isCommittingStagedDeletions = false
            inFlightDeletionAssetIDs.subtract(commitIDSet)
        }
        showStagedTrashPopover = false

        let batchAssets: [PhotoAsset] = recordsToCommit.map { rec in
            if let cached = stagedAssetSnapshotsByID[rec.assetID] {
                return cached
            }
            return PhotoAsset(
                id: rec.assetID,
                filename: rec.filename,
                origin: .photoLibrary(localIdentifier: rec.localIdentifier),
                metadata: EXIFMetadata()
            )
        }

        let deletedCount: Int
        do {
            deletedCount = try await services.exporter.deleteAssets(batchAssets)
        } catch is CancellationError {
            showTransientHUD("Staged Trash Kept (\(stagedPhotoDeletions.count))")
            return 0
        } catch {
            Self.logger.error("Commit staged photo deletions failed: \(error.localizedDescription)")
            presentPersistenceError("Could not delete staged photos: \(error.localizedDescription)")
            return 0
        }

        guard deletedCount > 0 else {
            showTransientHUD("Staged Trash Kept (\(stagedPhotoDeletions.count))")
            return 0
        }

        let committedIDs = recordsToCommit.map(\.assetID)
        let committedSet = Set(committedIDs)
        stagedPhotoDeletions.removeAll { committedSet.contains($0.assetID) }
        for id in committedIDs {
            stagedAssetSnapshotsByID.removeValue(forKey: id)
            stagedAssetSourceAlbumIDByID.removeValue(forKey: id)
        }

        // Permanent Photos deletion committed: invalidate all prior staged-deletion undo actions so
        // ⌘Z / ⌃Z can never resurrect permanently deleted Apple Photos.
        deletionSessionEpoch &+= 1
        undoManager.removeAllActions()

        do {
            let activeCatalog = try await resolveCatalog()
            try await activeCatalog.removeStates(for: committedIDs)
            if stagedPhotoDeletions.isEmpty {
                try await activeCatalog.clearAllStagedPhotoDeletions()
            } else {
                try await activeCatalog.removeStagedPhotoDeletions(assetIDs: committedIDs)
            }
        } catch is CancellationError {
            // Non-fatal
        } catch {
            Self.logger.error("Failed clearing committed staged deletions from catalog: \(error.localizedDescription)")
            presentPersistenceError("Could not clear committed trash state in catalog: \(error.localizedDescription)")
        }

        let noun = deletedCount == 1 ? "Photo" : "Photos"
        showTransientHUD("Moved \(deletedCount) \(noun) to Recently Deleted")
        return deletedCount
    }

    /// Synchronously spawns `commitStagedPhotoDeletions()` from toolbar buttons, popovers, or menus.
    public func triggerCommitStagedPhotoDeletions() {
        Task {
            _ = await commitStagedPhotoDeletions()
        }
    }

    /// Restores specific staged Apple Photos deletions (or all staged deletions when `assetIDs == nil`)
    /// back out of the staged queue and immediately restores in-session snapshots into the live album.
    ///
    /// Args:
    ///   assetIDs: Optional subset of `PhotoAsset.id` values to restore (`nil` restores every staged item).
    ///
    /// Note:
    ///   Follows Apple's Human Interface Guidelines (https://developer.apple.com/design/human-interface-guidelines)
    ///   for instant reversible restoration without losing session state.
    public func restoreStagedPhotoDeletions(assetIDs: [String]? = nil) {
        let requestedIDs: Set<String> = assetIDs.map(Set.init) ?? Set(stagedPhotoDeletions.map(\.assetID))
        let existingStagedIDs = Set(stagedPhotoDeletions.map(\.assetID))
        let idsToRestore = requestedIDs.intersection(existingStagedIDs)
        guard !idsToRestore.isEmpty else { return }

        stagedPhotoDeletions.removeAll { idsToRestore.contains($0.assetID) }
        if stagedPhotoDeletions.isEmpty {
            showStagedTrashPopover = false
        }

        let idsArray = Array(idsToRestore)
        Task { [weak self] in
            guard let self else { return }
            do {
                let activeCatalog = try await self.resolveCatalog()
                try await activeCatalog.removeStagedPhotoDeletions(assetIDs: idsArray)
            } catch is CancellationError {
                return
            } catch {
                Self.logger.error("Failed removing restored staged deletions from catalog: \(error.localizedDescription)")
                self.presentPersistenceError("Could not update staged trash in catalog: \(error.localizedDescription)")
            }
        }

        if case let .photosAlbum(album) = activeSource {
            let missingIDs = idsArray.filter { assetIndexByID[$0] == nil }
            var snapshotsToInsert: [PhotoAsset] = []
            var needsAlbumReload = false

            for id in missingIDs {
                if let snapshot = stagedAssetSnapshotsByID[id] {
                    if let sourceAlbumID = stagedAssetSourceAlbumIDByID[id], sourceAlbumID != album.id {
                        continue
                    }
                    snapshotsToInsert.append(snapshot)
                } else {
                    needsAlbumReload = true
                }
            }

            if !needsAlbumReload && !snapshotsToInsert.isEmpty {
                let priorGroupsByID = Dictionary(
                    groups.map { ($0.id, $0) },
                    uniquingKeysWith: { first, _ in first }
                )
                let priorRefinedKindByAssetID: [String: GroupKind] = groups.reduce(into: [:]) { acc, grp in
                    if grp.kind == .focusBracket || grp.kind == .panorama {
                        for aid in grp.assetIDs {
                            acc[aid] = grp.kind
                        }
                    }
                }

                var mergedAssets = assets
                mergedAssets.append(contentsOf: snapshotsToInsert)
                mergedAssets.sort(by: PhotoAsset.chronologicalOrder)

                let mergedAssetOverrideByID: [String: GroupKind] = mergedAssets.reduce(into: [:]) { acc, item in
                    if let overrideKind = item.groupKindOverride {
                        acc[item.id] = overrideKind
                    }
                }

                let regrouped = TemporalGrouper(maxBurstGapSeconds: burstMaxGapSeconds)
                    .group(assets: mergedAssets)
                    .map { grp -> PhotoGroup in
                        var copy = grp
                        if copy.assetIDs.count > 1 {
                            if let overrideKind = copy.assetIDs.compactMap({ mergedAssetOverrideByID[$0] }).first {
                                copy.kind = overrideKind
                            } else if let prior = priorGroupsByID[copy.id] {
                                copy.kind = prior.kind
                            } else if let refinedKind = copy.assetIDs.compactMap({ priorRefinedKindByAssetID[$0] }).first {
                                copy.kind = refinedKind
                            }
                        }
                        return copy
                    }

                assets = mergedAssets
                let sanitizedRegrouped = sanitizeGroupsAgainstLiveAssets(regrouped)
                let restoredSet = Set(snapshotsToInsert.map(\.id))
                let restoredGroupMemberIDs = sanitizedRegrouped
                    .filter { $0.assetIDs.contains(where: { restoredSet.contains($0) }) }
                    .flatMap(\.assetIDs)
                recordUserGroupMutation(forAssetIDs: restoredGroupMemberIDs)
                setGroupsAsSystemUpdate(sanitizedRegrouped)

                if selectedAssetID == nil, let firstRestored = snapshotsToInsert.first {
                    selectAsset(id: firstRestored.id, forceReload: false)
                }
            } else if needsAlbumReload {
                openPhotosAlbum(album)
            }
        }

        for id in idsArray {
            stagedAssetSnapshotsByID.removeValue(forKey: id)
            stagedAssetSourceAlbumIDByID.removeValue(forKey: id)
        }

        let noun = idsToRestore.count == 1 ? "Photo" : "Photos"
        showTransientHUD("Restored \(idsToRestore.count) \(noun)")
    }

    /// Deletes all currently selected groups in `Gallery` mode or all currently selected photos
    /// in `Loupe` mode (`⌫` / `⌦` / `⌘⌫`).
    ///
    /// Args:
    ///   confirmLocalTrash: Whether to show a confirmation dialog for local filesystem photos.
    ///
    /// Note:
    ///   Follows Apple's Human Interface Guidelines (https://developer.apple.com/design/human-interface-guidelines)
    ///   for reversible batch deletion using Finder Trash and Apple Photos Recently Deleted.
    public func deleteSelectedPhotoOrGroup(confirmLocalTrash: Bool = true) {
        let targetIDs: [String]
        switch workspaceMode {
        case .gallery:
            targetIDs = selectedGalleryPhotoAssetIDs
        case .loupe, .insights:
            targetIDs = effectiveSelectedAssetIDs
        }
        guard !targetIDs.isEmpty else { return }
        Task {
            _ = await deleteAssets(ids: targetIDs, confirmLocalTrash: confirmLocalTrash)
        }
    }

    /// Keeps a single winning photo in a multi-frame group untouched and safely deletes
    /// or stages all other frames in that group for Apple Photos Recently Deleted or macOS Trash.
    ///
    /// Args:
    ///   winnerAssetID: Optional winning `PhotoAsset.id`. Defaults to `selectedAssetID`, then the group's
    ///     `recommendedAssetID` or `primaryAssetID`.
    ///   groupID: Optional target `PhotoGroup.id`. Defaults to `selectedGroupID`.
    ///   confirmLocalTrash: When `true`, shows a confirmation alert before moving local files to macOS Trash.
    ///
    /// Returns:
    ///   Number of non-winner frames deleted or staged from the group (`0` if cancelled or group has `< 2` frames).
    ///
    /// Note:
    ///   Follows Apple's Human Interface Guidelines (https://developer.apple.com/design/human-interface-guidelines)
    ///   for reversible photo culling with single-step Undo/Redo across staged deletions.
    @discardableResult
    public func keepOnlyAssetInGroup(
        winnerAssetID: String? = nil,
        inGroupID groupID: String? = nil,
        confirmLocalTrash: Bool = true
    ) async -> Int {
        let targetGroup = groupID.flatMap { group(forID: $0) } ?? selectedGroup
        guard let targetGroup, targetGroup.count > 1 else { return 0 }

        let selectedIfMember = selectedAssetID.flatMap { targetGroup.assetIDs.contains($0) ? $0 : nil }
        let resolvedWinnerID = winnerAssetID
            ?? selectedIfMember
            ?? targetGroup.recommendedAssetID
            ?? targetGroup.primaryAssetID
        guard let winnerID = resolvedWinnerID, targetGroup.assetIDs.contains(winnerID) else {
            return 0
        }

        let otherIDs = targetGroup.assetIDs.filter { $0 != winnerID && !inFlightDeletionAssetIDs.contains($0) }
        guard !otherIDs.isEmpty else { return 0 }

        // Capture the next visible group neighbor before pruning so filters where the downgraded
        // 1-frame `.single` leaves `filteredGroups` (e.g. `.bursts`) advance smoothly instead of stranding.
        let preCullVisibleGroups = filteredGroups
        let preCullNextGroupID: String?
        if let gIdx = preCullVisibleGroups.firstIndex(where: { $0.id == targetGroup.id }) {
            let forward = preCullVisibleGroups[(gIdx + 1)...].first { $0.id != targetGroup.id }
            let backward = preCullVisibleGroups[..<gIdx].last { $0.id != targetGroup.id }
            preCullNextGroupID = (forward ?? backward)?.id
        } else {
            preCullNextGroupID = nil
        }

        if selectedGroupID == targetGroup.id && selectedAssetID != winnerID {
            selectAsset(id: winnerID)
        }

        let otherTargets = otherIDs.compactMap { asset(forID: $0) }
        let allOtherArePhotoLibrary = !otherTargets.isEmpty && otherTargets.allSatisfy {
            if case .photoLibrary = $0.origin { return true }
            return false
        }

        if stageApplePhotosDeletions && allOtherArePhotoLibrary {
            let otherIDSet = Set(otherTargets.map(\.id))
            inFlightDeletionAssetIDs.formUnion(otherIDSet)
            defer { inFlightDeletionAssetIDs.subtract(otherIDSet) }

            let records = stageApplePhotosDeletionsInMemory(
                photoTargets: otherTargets,
                registerUndo: true
            )
            guard !records.isEmpty else { return 0 }

            do {
                let activeCatalog = try await resolveCatalog()
                try await activeCatalog.addStagedPhotoDeletions(records)
            } catch is CancellationError {
                // Non-fatal
            } catch {
                Self.logger.error("Failed persisting staged keep-only deletions: \(error.localizedDescription)")
                presentPersistenceError("Could not persist staged deletions to catalog: \(error.localizedDescription)")
            }

            isCompareModeActive = false
            compareCandidateAssetID = nil
            applyPostCullSelection(winnerID: winnerID, preCullNextGroupID: preCullNextGroupID)

            let frameNoun = records.count == 1 ? "Frame" : "Frames"
            showTransientHUD("Kept Winner · Staged \(records.count) \(frameNoun) for Trash")
            return records.count
        }

        let deletedCount = await deleteAssets(ids: otherIDs, confirmLocalTrash: confirmLocalTrash)
        guard deletedCount > 0 else { return 0 }

        isCompareModeActive = false
        compareCandidateAssetID = nil
        applyPostCullSelection(winnerID: winnerID, preCullNextGroupID: preCullNextGroupID)

        let isPhotoLibrary: Bool
        if case .photoLibrary = asset(forID: winnerID)?.origin {
            isPhotoLibrary = true
        } else {
            isPhotoLibrary = false
        }
        let frameNoun = deletedCount == 1 ? "Frame" : "Frames"
        showTransientHUD("Kept Winner · Moved \(deletedCount) \(frameNoun) to \(isPhotoLibrary ? "Recently Deleted" : "Trash")")
        return deletedCount
    }

    /// Reconciles selection after `keepOnlyAssetInGroup` culls non-winner frames:
    /// stays focused on `winnerID` when its surviving 1-frame `.single` group remains visible
    /// in `filteredGroups`, or advances smoothly to the next visible group when filtered out
    /// (for example while working inside the `.bursts` filter).
    ///
    /// Args:
    ///   winnerID: Surviving winning `PhotoAsset.id`.
    ///   preCullNextGroupID: Adjacent `PhotoGroup.id` computed from `filteredGroups` prior to culling.
    ///
    /// Note:
    ///   Follows Apple's Human Interface Guidelines (https://developer.apple.com/design/human-interface-guidelines)
    ///   for predictable post-action focus and filter-aware navigation.
    private func applyPostCullSelection(winnerID: String, preCullNextGroupID: String?) {
        let survivingWinnerGroupID = owningGroupIDByAssetID[winnerID]
        let currentVisibleGroups = filteredGroups
        let isWinnerVisible: Bool
        if let survivingWinnerGroupID {
            isWinnerVisible = currentVisibleGroups.contains { $0.id == survivingWinnerGroupID }
        } else {
            isWinnerVisible = false
        }

        if isWinnerVisible {
            if let survivingGID = survivingWinnerGroupID,
               let survivingGroup = group(forID: survivingGID) {
                if workspaceMode == .gallery {
                    selectGroup(survivingGroup)
                } else {
                    if selectedGroupID != survivingGID {
                        isUpdatingMultiSelectionInternally = true
                        selectedGroupID = survivingGID
                        selectedGroupIDs = [survivingGID]
                        groupSelectionAnchorID = survivingGID
                        isUpdatingMultiSelectionInternally = false
                    }
                    if selectedAssetID != winnerID {
                        selectAsset(id: winnerID)
                    }
                }
            } else if asset(forID: winnerID) != nil, selectedAssetID != winnerID {
                selectAsset(id: winnerID)
            }
            return
        }

        if let nextVisibleGroup = preCullNextGroupID
            .flatMap({ nextID in currentVisibleGroups.first(where: { $0.id == nextID }) })
            ?? currentVisibleGroups.first {
            selectGroup(nextVisibleGroup)
        } else if workspaceMode == .gallery {
            selectGroup(nil)
        } else if asset(forID: winnerID) != nil, selectedAssetID != winnerID {
            selectAsset(id: winnerID)
        }
    }

    /// Synchronously triggers `keepOnlyAssetInGroup` from toolbar/HUD buttons or keyboard shortcuts (`⌥⌫`).
    ///
    /// Args:
    ///   winnerAssetID: Optional winning `PhotoAsset.id` override (defaults to active selection).
    ///   groupID: Optional target `PhotoGroup.id` override (defaults to `selectedGroupID`).
    ///   confirmLocalTrash: Whether to prompt before moving local files to macOS Trash.
    public func triggerKeepOnlySelectedInGroup(
        winnerAssetID: String? = nil,
        inGroupID groupID: String? = nil,
        confirmLocalTrash: Bool = true
    ) {
        Task {
            _ = await keepOnlyAssetInGroup(
                winnerAssetID: winnerAssetID,
                inGroupID: groupID,
                confirmLocalTrash: confirmLocalTrash
            )
        }
    }

    // MARK: - Classification Feedback & Persistent Overrides

    private struct WildlifeCorrectionSnapshot: Sendable {
        let label: String?
        let family: String?
        let scanned: Bool
        let prediction: SpeciesPrediction?
        let subjectBox: NormalizedBoundingBox?
        let updateSubjectBox: Bool
    }

    /// Reclassifies a misclassified group (e.g., a false `.panorama` or `.focusBracket`) to `correctedKind`,
    /// locks `groupKindOverride` persistently across restarts in `SidecarCatalog`, logs a structured
    /// `ClassificationFeedbackRecord`, and registers full `UndoManager` Undo/Redo.
    ///
    /// Args:
    ///   group: Target `PhotoGroup` to reclassify.
    ///   correctedKind: User-assigned corrected `GroupKind`.
    ///   note: Optional diagnostic or user note logged with the feedback record.
    ///
    /// Returns:
    ///   `true` if `group` was found and updated, or `false` if `group` is no longer present.
    @discardableResult
    public func flagGroupMisclassification(
        _ group: PhotoGroup,
        correctedKind: GroupKind,
        note: String? = nil
    ) -> Bool {
        guard let idx = groupIndex(forID: group.id), groups.indices.contains(idx) else {
            return false
        }
        let previousGroup = groups[idx]
        let reclassified = services.grouper.reclassifyGroup(previousGroup, to: correctedKind)
        let targetOverrides: [String: GroupKind?] = Dictionary(
            uniqueKeysWithValues: previousGroup.assetIDs.map { ($0, correctedKind) }
        )
        let representativeFocal = previousGroup.primaryAssetID.flatMap { asset(forID: $0)?.metadata.focalLengthMM }
            ?? previousGroup.assetIDs.compactMap { asset(forID: $0)?.metadata.focalLengthMM }.first

        let feedback = ClassificationFeedbackRecord(
            kind: .groupKind,
            assetIDs: previousGroup.assetIDs,
            predictedValue: previousGroup.kind.rawValue,
            correctedValue: correctedKind.rawValue,
            focalLengthMM: representativeFocal,
            frameCount: previousGroup.count,
            note: note
        )

        applyGroupReclassification(
            groupID: previousGroup.id,
            targetGroup: reclassified,
            targetOverrides: targetOverrides,
            actionName: "Convert to \(correctedKind.displayName)",
            hudMessage: "Flagged: Converted to \(correctedKind.displayName)",
            feedbackRecord: feedback
        )
        return true
    }

    private func applyGroupReclassification(
        groupID: String,
        targetGroup: PhotoGroup,
        targetOverrides: [String: GroupKind?],
        actionName: String,
        hudMessage: String,
        feedbackRecord: ClassificationFeedbackRecord?
    ) {
        guard let idx = groupIndex(forID: groupID), groups.indices.contains(idx) else { return }
        let previousGroup = groups[idx]
        let previousOverrides: [String: GroupKind?] = Dictionary(
            uniqueKeysWithValues: previousGroup.assetIDs.map { ($0, asset(forID: $0)?.groupKindOverride) }
        )

        recordUserGroupMutation(forAssetIDs: targetGroup.assetIDs)
        isSystemGroupUpdate = true
        groups[idx] = targetGroup
        isSystemGroupUpdate = false
        focusStackResults.removeValue(forKey: groupID)
        panoramaResults.removeValue(forKey: groupID)
        unsavedMergedGroupIDs.remove(groupID)
        savedMasterIdentifierByGroupID.removeValue(forKey: groupID)

        var batchWrites: [CatalogBatchWrite] = []
        batchWrites.reserveCapacity(targetGroup.assetIDs.count)

        mutateAssetsInPlace(ids: targetGroup.assetIDs, invalidatesFilters: true) { item in
            let nextOverride = targetOverrides[item.id] ?? nil
            item.groupKindOverride = nextOverride
            batchWrites.append(
                CatalogBatchWrite(
                    assetID: item.id,
                    groupKindOverrideUpdate: .set(nextOverride)
                )
            )
        }

        if targetGroup.kind == .burst && selectedGroupID == groupID {
            ensureSelectedGroupScoredIfNeeded()
        }

        showTransientHUD(hudMessage)
        persistFeedbackAndBatchWrites(
            batchWrites: batchWrites,
            feedbackRecords: feedbackRecord.map { [$0] } ?? []
        )

        undoManager.setActionName(actionName)
        undoManager.registerUndo(withTarget: self) { target in
            target.applyGroupReclassification(
                groupID: groupID,
                targetGroup: previousGroup,
                targetOverrides: previousOverrides,
                actionName: actionName,
                hudMessage: "Undid \(actionName)",
                feedbackRecord: nil
            )
        }
    }

    /// Batch-converts all `.panorama` groups in the current view (or entire library when no text/species
    /// search narrows them out) into `.burst` groups with single-step Undo/Redo, a single WAL SQLite
    /// batch transaction, and structured `ClassificationFeedbackRecord` logging per converted group.
    ///
    /// Returns:
    ///   The number of panorama groups converted to bursts.
    @discardableResult
    public func convertAllPanoramasInViewToBursts() -> Int {
        let visiblePanos = filteredGroups.filter { $0.kind == .panorama }
        let targets: [PhotoGroup]
        if !visiblePanos.isEmpty {
            targets = visiblePanos
        } else if groupFilter == .panoramas
            || (searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && speciesFilterLabel == nil
                && speciesFamilyFilterLabel == nil
                && insightsDrilldownFilter == nil) {
            targets = groups.filter { $0.kind == .panorama }
        } else {
            targets = []
        }

        guard !targets.isEmpty else { return 0 }

        var nextGroupsByID: [String: PhotoGroup] = [:]
        nextGroupsByID.reserveCapacity(targets.count)
        var nextOverrides: [String: GroupKind?] = [:]
        var feedbackRecords: [ClassificationFeedbackRecord] = []
        feedbackRecords.reserveCapacity(targets.count)

        for grp in targets {
            nextGroupsByID[grp.id] = services.grouper.reclassifyGroup(grp, to: .burst)
            for assetID in grp.assetIDs {
                nextOverrides[assetID] = .burst
            }
            let repFocal = grp.primaryAssetID.flatMap { asset(forID: $0)?.metadata.focalLengthMM }
                ?? grp.assetIDs.compactMap { asset(forID: $0)?.metadata.focalLengthMM }.first
            feedbackRecords.append(
                ClassificationFeedbackRecord(
                    kind: .groupKind,
                    assetIDs: grp.assetIDs,
                    predictedValue: GroupKind.panorama.rawValue,
                    correctedValue: GroupKind.burst.rawValue,
                    focalLengthMM: repFocal,
                    frameCount: grp.count,
                    note: "Batch converted panoramas in view to bursts"
                )
            )
        }

        let count = targets.count
        let noun = count == 1 ? "Panorama" : "Panoramas"
        applyBatchGroupReclassification(
            targetGroupsByID: nextGroupsByID,
            targetOverrides: nextOverrides,
            actionName: "Convert \(count) \(noun) to Bursts",
            hudMessage: "Converted \(count) \(noun) to Bursts",
            feedbackRecords: feedbackRecords
        )

        if groupFilter == .panoramas {
            groupFilter = .all
        }
        return count
    }

    private func applyBatchGroupReclassification(
        targetGroupsByID: [String: PhotoGroup],
        targetOverrides: [String: GroupKind?],
        actionName: String,
        hudMessage: String,
        feedbackRecords: [ClassificationFeedbackRecord]
    ) {
        guard !targetGroupsByID.isEmpty else { return }

        var previousGroupsByID: [String: PhotoGroup] = [:]
        previousGroupsByID.reserveCapacity(targetGroupsByID.count)
        var previousOverrides: [String: GroupKind?] = [:]
        var affectedAssetIDs: [String] = []
        var seenAssets = Set<String>()

        var updatedGroups = groups
        var didChangeAnyGroup = false
        for idx in updatedGroups.indices {
            let gid = updatedGroups[idx].id
            guard let replacement = targetGroupsByID[gid] else { continue }
            let oldGroup = updatedGroups[idx]
            previousGroupsByID[gid] = oldGroup
            updatedGroups[idx] = replacement
            didChangeAnyGroup = true
            focusStackResults.removeValue(forKey: gid)
            panoramaResults.removeValue(forKey: gid)
            unsavedMergedGroupIDs.remove(gid)
            savedMasterIdentifierByGroupID.removeValue(forKey: gid)
            for assetID in oldGroup.assetIDs where seenAssets.insert(assetID).inserted {
                previousOverrides[assetID] = asset(forID: assetID)?.groupKindOverride
                affectedAssetIDs.append(assetID)
            }
        }
        guard didChangeAnyGroup else { return }

        recordUserGroupMutation(forAssetIDs: affectedAssetIDs)
        setGroupsAsSystemUpdate(updatedGroups)

        var batchWrites: [CatalogBatchWrite] = []
        batchWrites.reserveCapacity(affectedAssetIDs.count)

        mutateAssetsInPlace(ids: affectedAssetIDs, invalidatesFilters: true) { item in
            let nextOverride = targetOverrides[item.id] ?? nil
            item.groupKindOverride = nextOverride
            batchWrites.append(
                CatalogBatchWrite(
                    assetID: item.id,
                    groupKindOverrideUpdate: .set(nextOverride)
                )
            )
        }

        if let currentGroupID = selectedGroupID,
           targetGroupsByID[currentGroupID]?.kind == .burst {
            ensureSelectedGroupScoredIfNeeded()
        }

        showTransientHUD(hudMessage)
        persistFeedbackAndBatchWrites(
            batchWrites: batchWrites,
            feedbackRecords: feedbackRecords
        )

        undoManager.setActionName(actionName)
        undoManager.registerUndo(withTarget: self) { target in
            target.applyBatchGroupReclassification(
                targetGroupsByID: previousGroupsByID,
                targetOverrides: previousOverrides,
                actionName: actionName,
                hudMessage: "Undid \(actionName)",
                feedbackRecords: []
            )
        }
    }

    // MARK: - Manual Group Combine & Split

    private struct ManualGroupAssetState: Sendable {
        let manualGroupID: String?
        let groupKindOverride: GroupKind?
    }

    private struct GroupSelectionSnapshot: Sendable {
        let selectedGroupID: String?
        let selectedGroupIDs: Set<String>
        let groupSelectionAnchorID: String?
        let selectedAssetID: String?
    }

    /// Returns `true` when every member of `group` exists, carries a non-empty `manualGroupID`,
    /// and shares the exact same `manualGroupID`.
    ///
    /// Args:
    ///   group: Target `PhotoGroup` to inspect.
    ///
    /// Returns:
    ///   `true` if the group is a user-combined manual group.
    public func isManuallyCombinedGroup(_ group: PhotoGroup) -> Bool {
        guard !group.assetIDs.isEmpty else { return false }
        var expectedManualID: String?
        for assetID in group.assetIDs {
            guard let item = asset(forID: assetID),
                  let manualID = item.manualGroupID,
                  !manualID.isEmpty else {
                return false
            }
            if let expectedManualID {
                if manualID != expectedManualID {
                    return false
                }
            } else {
                expectedManualID = manualID
            }
        }
        return expectedManualID != nil
    }

    /// Combines all currently multi-selected groups in `groups` order into a single manually locked group.
    ///
    /// Args:
    ///   explicitKind: Optional `GroupKind` override; when `nil`, inherits the shared non-`.single` kind
    ///     of source groups or falls back to `.burst`.
    ///
    /// Returns:
    ///   The newly created combined `PhotoGroup`, or `nil` when fewer than 2 live groups are selected.
    @discardableResult
    public func combineSelectedGroups(as explicitKind: GroupKind? = nil) -> PhotoGroup? {
        guard selectedGroupIDs.count >= 2 else { return nil }
        let selected = groups.filter { selectedGroupIDs.contains($0.id) }
        guard selected.count >= 2 else { return nil }
        return combineGroups(selected, as: explicitKind)
    }

    /// Combines two or more live groups into a single persistent manually locked group with full Undo/Redo,
    /// linked merged-master preservation, and SQLite `manual_group_id` / `group_kind_override` persistence.
    ///
    /// Args:
    ///   targetGroups: Candidate groups to combine (deduplicated and filtered to live `groups`).
    ///   explicitKind: Optional `GroupKind` override; when `nil`, inherits the shared non-`.single` kind
    ///     across `targetGroups` or falls back to `.burst`.
    ///
    /// Returns:
    ///   The newly created combined `PhotoGroup`, or `nil` if fewer than 2 live groups/assets qualify.
    @discardableResult
    public func combineGroups(_ targetGroups: [PhotoGroup], as explicitKind: GroupKind? = nil) -> PhotoGroup? {
        guard targetGroups.count >= 2 else { return nil }

        var seenGroupIDs = Set<String>()
        var indexedLiveGroups: [(index: Int, group: PhotoGroup)] = []
        indexedLiveGroups.reserveCapacity(targetGroups.count)
        for candidate in targetGroups {
            guard seenGroupIDs.insert(candidate.id).inserted,
                  let idx = groupIndex(forID: candidate.id),
                  groups.indices.contains(idx) else {
                continue
            }
            indexedLiveGroups.append((index: idx, group: groups[idx]))
        }
        guard indexedLiveGroups.count >= 2 else { return nil }
        indexedLiveGroups.sort { $0.index < $1.index }
        let liveTargetGroups = indexedLiveGroups.map(\.group)

        var seenAssetIDs = Set<String>()
        var memberAssets: [PhotoAsset] = []
        for grp in liveTargetGroups {
            for assetID in grp.assetIDs where seenAssetIDs.insert(assetID).inserted {
                if let item = asset(forID: assetID) {
                    memberAssets.append(item)
                }
            }
        }
        guard memberAssets.count >= 2 else { return nil }

        memberAssets.sort(by: PhotoAsset.chronologicalOrder)
        let combinedIDs = memberAssets.map(\.id)
        let combinedIDSet = Set(combinedIDs)

        let resolvedKind: GroupKind
        if let explicitKind {
            resolvedKind = explicitKind
        } else {
            let nonSingleKinds = Set(liveTargetGroups.compactMap { $0.kind == .single ? nil : $0.kind })
            resolvedKind = nonSingleKinds.count == 1 ? nonSingleKinds.first! : .burst
        }

        let recommendedAssetID: String?
        if resolvedKind == .burst {
            let sharpest = memberAssets
                .compactMap { item -> (id: String, score: Double)? in
                    guard let score = item.sharpnessScore else { return nil }
                    return (item.id, score)
                }
                .max { $0.score < $1.score }?.id
            if let sharpest {
                recommendedAssetID = sharpest
            } else {
                recommendedAssetID = liveTargetGroups
                    .compactMap(\.recommendedAssetID)
                    .first(where: { combinedIDSet.contains($0) })
            }
        } else {
            recommendedAssetID = nil
        }

        let combinedGroup = PhotoGroup(
            id: "manual-\(UUID().uuidString.lowercased())",
            kind: resolvedKind,
            assetIDs: combinedIDs,
            recommendedAssetID: recommendedAssetID,
            startDate: memberAssets.first?.metadata.captureDate,
            endDate: memberAssets.last?.metadata.captureDate,
            customTitle: liveTargetGroups.compactMap(\.customTitle).first
        )

        var nextAssetStates: [String: ManualGroupAssetState] = [:]
        nextAssetStates.reserveCapacity(combinedIDs.count)
        for assetID in combinedIDs {
            nextAssetStates[assetID] = ManualGroupAssetState(
                manualGroupID: combinedGroup.id,
                groupKindOverride: resolvedKind
            )
        }

        let bestMasterSourceID = bestOverlappingMasterSourceGroupID(
            among: liveTargetGroups,
            targetAssetIDSet: combinedIDSet
        )
        let masterRekey: (from: String, to: String)? = bestMasterSourceID.map { ($0, combinedGroup.id) }

        let nextAssetID = selectedAssetID.flatMap { combinedIDSet.contains($0) ? $0 : nil }
            ?? combinedGroup.primaryAssetID
        let nextSelection = GroupSelectionSnapshot(
            selectedGroupID: combinedGroup.id,
            selectedGroupIDs: [combinedGroup.id],
            groupSelectionAnchorID: combinedGroup.id,
            selectedAssetID: nextAssetID
        )

        let actionName = "Combine \(liveTargetGroups.count) Groups"
        let hudMessage = "Combined \(combinedGroup.count) Photos as \(resolvedKind.displayName)"
        let undoHUDMessage = "Undid \(actionName)"
        let scoreGroupID: String? = (resolvedKind == .burst && recommendedAssetID == nil) ? combinedGroup.id : nil

        applyGroupTopologyTransition(
            removedGroupIDs: Set(liveTargetGroups.map(\.id)),
            insertedGroups: [combinedGroup],
            orderedAssetIDs: combinedIDs,
            assetStates: nextAssetStates,
            lockedAssetIDs: combinedIDSet,
            masterRekey: masterRekey,
            restoreExcludedSlices: nil,
            selection: nextSelection,
            actionName: actionName,
            hudMessage: hudMessage,
            undoHUDMessage: undoHUDMessage,
            redoHUDMessage: hudMessage,
            scoreIfUnrankedBurstGroupID: scoreGroupID
        )

        return combinedGroup
    }

    /// Splits a manually combined group back into temporal groups, clearing `manual_group_id` and
    /// `group_kind_override` in memory and SQLite, preserving sharpness scores and linked merged masters,
    /// and registering full Undo/Redo.
    ///
    /// Args:
    ///   group: Target manually combined `PhotoGroup` to split.
    ///
    /// Returns:
    ///   The resulting split `PhotoGroup` entries, or an empty array if `group` is not eligible.
    @discardableResult
    public func splitCombinedGroup(_ group: PhotoGroup) -> [PhotoGroup] {
        guard let idx = groupIndex(forID: group.id), groups.indices.contains(idx) else {
            return []
        }
        let liveGroup = groups[idx]
        let memberAssets = liveGroup.assetIDs.compactMap { asset(forID: $0) }
        guard memberAssets.contains(where: { !($0.manualGroupID?.isEmpty ?? true) }) else {
            return []
        }

        let clearedMembers = memberAssets.map { item -> PhotoAsset in
            var copy = item
            copy.manualGroupID = nil
            copy.groupKindOverride = nil
            return copy
        }
        let splitGroups = TemporalGrouper(maxBurstGapSeconds: burstMaxGapSeconds).group(assets: clearedMembers)
        guard !splitGroups.isEmpty else { return [] }

        let memberIDs = memberAssets.map(\.id)
        var nextAssetStates: [String: ManualGroupAssetState] = [:]
        nextAssetStates.reserveCapacity(memberIDs.count)
        for assetID in memberIDs {
            nextAssetStates[assetID] = ManualGroupAssetState(
                manualGroupID: nil,
                groupKindOverride: nil
            )
        }

        let masterRekey: (from: String, to: String)?
        if hasMergedMasterState(for: liveGroup.id),
           let bestChildID = bestSplitChildGroupID(for: liveGroup, among: splitGroups),
           bestChildID != liveGroup.id {
            masterRekey = (liveGroup.id, bestChildID)
        } else {
            masterRekey = nil
        }

        let targetChild = selectedAssetID.flatMap { activeID in
            splitGroups.first(where: { $0.assetIDs.contains(activeID) })
        } ?? splitGroups[0]
        let nextAssetID = selectedAssetID.flatMap { targetChild.assetIDs.contains($0) ? $0 : nil }
            ?? targetChild.primaryAssetID
        let nextSelection = GroupSelectionSnapshot(
            selectedGroupID: targetChild.id,
            selectedGroupIDs: [targetChild.id],
            groupSelectionAnchorID: targetChild.id,
            selectedAssetID: nextAssetID
        )

        let actionName = "Split Combined Group"
        let hudMessage = "Split Combined Group into \(splitGroups.count)"
        let undoHUDMessage = "Undid \(actionName)"
        let scoreGroupID: String? = (targetChild.kind == .burst && targetChild.recommendedAssetID == nil)
            ? targetChild.id
            : nil

        applyGroupTopologyTransition(
            removedGroupIDs: [liveGroup.id],
            insertedGroups: splitGroups,
            orderedAssetIDs: memberIDs,
            assetStates: nextAssetStates,
            lockedAssetIDs: [],
            masterRekey: masterRekey,
            restoreExcludedSlices: nil,
            selection: nextSelection,
            actionName: actionName,
            hudMessage: hudMessage,
            undoHUDMessage: undoHUDMessage,
            redoHUDMessage: hudMessage,
            scoreIfUnrankedBurstGroupID: scoreGroupID
        )

        return splitGroups
    }

    private func hasMergedMasterState(for groupID: String) -> Bool {
        let workflow = ContextualWorkflowController.shared(for: self)
        return focusStackResults[groupID] != nil
            || panoramaResults[groupID] != nil
            || linkedMergedMastersByGroupID[groupID] != nil
            || savedMasterIdentifierByGroupID[groupID] != nil
            || unsavedMergedGroupIDs.contains(groupID)
            || excludedFocusSliceIDs[groupID] != nil
            || workflow.hiddenMergedGroupIDs.contains(groupID)
    }

    private func bestOverlappingMasterSourceGroupID(
        among sourceGroups: [PhotoGroup],
        targetAssetIDSet: Set<String>
    ) -> String? {
        var bestID: String?
        var bestOverlap = -1
        var bestCreatedAt: Date = .distantPast
        for grp in sourceGroups where hasMergedMasterState(for: grp.id) {
            let candidateIDs = linkedMergedMastersByGroupID[grp.id]?.sourceAssetIDs ?? grp.assetIDs
            var overlap = 0
            for id in candidateIDs where targetAssetIDSet.contains(id) {
                overlap += 1
            }
            if overlap == 0 && linkedMergedMastersByGroupID[grp.id] != nil {
                for id in grp.assetIDs where targetAssetIDSet.contains(id) {
                    overlap += 1
                }
            }
            let createdAt = linkedMergedMastersByGroupID[grp.id]?.createdAt ?? .distantPast
            if bestID == nil
                || overlap > bestOverlap
                || (overlap == bestOverlap && createdAt > bestCreatedAt) {
                bestID = grp.id
                bestOverlap = overlap
                bestCreatedAt = createdAt
            }
        }
        return bestID
    }

    private func bestSplitChildGroupID(
        for sourceGroup: PhotoGroup,
        among splitGroups: [PhotoGroup]
    ) -> String? {
        guard let first = splitGroups.first else { return nil }
        let candidateSet = Set(linkedMergedMastersByGroupID[sourceGroup.id]?.sourceAssetIDs ?? sourceGroup.assetIDs)
        var bestID = first.id
        var bestOverlap = -1
        for child in splitGroups {
            var overlap = 0
            for id in child.assetIDs where candidateSet.contains(id) {
                overlap += 1
            }
            if overlap > bestOverlap {
                bestOverlap = overlap
                bestID = child.id
            }
        }
        if bestOverlap == 0 {
            let sourceSet = Set(sourceGroup.assetIDs)
            for child in splitGroups {
                var overlap = 0
                for id in child.assetIDs where sourceSet.contains(id) {
                    overlap += 1
                }
                if overlap > bestOverlap {
                    bestOverlap = overlap
                    bestID = child.id
                }
            }
        }
        return bestID
    }

    private func applyGroupTopologyTransition(
        removedGroupIDs: Set<String>,
        insertedGroups: [PhotoGroup],
        orderedAssetIDs: [String],
        assetStates: [String: ManualGroupAssetState],
        lockedAssetIDs: Set<String>,
        masterRekey: (from: String, to: String)?,
        restoreExcludedSlices: Set<String>?,
        selection: GroupSelectionSnapshot,
        actionName: String,
        hudMessage: String,
        undoHUDMessage: String,
        redoHUDMessage: String,
        scoreIfUnrankedBurstGroupID: String?
    ) {
        let previousRemovedGroups = groups.filter { removedGroupIDs.contains($0.id) }
        var previousAssetStates: [String: ManualGroupAssetState] = [:]
        previousAssetStates.reserveCapacity(orderedAssetIDs.count)
        var previousLockedAssetIDs = Set<String>()
        for id in orderedAssetIDs {
            let item = asset(forID: id)
            previousAssetStates[id] = ManualGroupAssetState(
                manualGroupID: item?.manualGroupID,
                groupKindOverride: item?.groupKindOverride
            )
            if userLockedGroupAssetIDs.contains(id) {
                previousLockedAssetIDs.insert(id)
            }
        }
        let previousSelection = GroupSelectionSnapshot(
            selectedGroupID: selectedGroupID,
            selectedGroupIDs: selectedGroupIDs,
            groupSelectionAnchorID: groupSelectionAnchorID,
            selectedAssetID: selectedAssetID
        )
        let capturedExcludedSlices: Set<String>? = masterRekey.flatMap { excludedFocusSliceIDs[$0.from] }

        func earliestAssetIndex(of grp: PhotoGroup) -> Int {
            var minIdx = Int.max
            for id in grp.assetIDs {
                if let idx = assetIndexByID[id], idx < minIdx {
                    minIdx = idx
                }
            }
            return minIdx
        }

        let survivingGroups = groups.filter { !removedGroupIDs.contains($0.id) }
        let sortedInserted = insertedGroups
            .enumerated()
            .sorted { lhs, rhs in
                let leftIdx = earliestAssetIndex(of: lhs.element)
                let rightIdx = earliestAssetIndex(of: rhs.element)
                if leftIdx != rightIdx {
                    return leftIdx < rightIdx
                }
                return lhs.offset < rhs.offset
            }
            .map(\.element)

        var mergedGroups: [PhotoGroup] = []
        mergedGroups.reserveCapacity(survivingGroups.count + sortedInserted.count)
        var surviveIdx = 0
        var insertIdx = 0
        while surviveIdx < survivingGroups.count && insertIdx < sortedInserted.count {
            if earliestAssetIndex(of: sortedInserted[insertIdx]) < earliestAssetIndex(of: survivingGroups[surviveIdx]) {
                mergedGroups.append(sortedInserted[insertIdx])
                insertIdx += 1
            } else {
                mergedGroups.append(survivingGroups[surviveIdx])
                surviveIdx += 1
            }
        }
        if surviveIdx < survivingGroups.count {
            mergedGroups.append(contentsOf: survivingGroups[surviveIdx...])
        }
        if insertIdx < sortedInserted.count {
            mergedGroups.append(contentsOf: sortedInserted[insertIdx...])
        }

        let finalGroups = sanitizeGroupsAgainstLiveAssets(mergedGroups)
        setGroupsAsSystemUpdate(finalGroups)

        var batchWrites: [CatalogBatchWrite] = []
        batchWrites.reserveCapacity(orderedAssetIDs.count)
        mutateAssetsInPlace(ids: orderedAssetIDs, invalidatesFilters: true) { item in
            guard let nextState = assetStates[item.id] else { return }
            item.manualGroupID = nextState.manualGroupID
            item.groupKindOverride = nextState.groupKindOverride
            batchWrites.append(
                CatalogBatchWrite(
                    assetID: item.id,
                    groupKindOverrideUpdate: .set(nextState.groupKindOverride),
                    manualGroupIDUpdate: .set(nextState.manualGroupID)
                )
            )
        }

        for id in orderedAssetIDs {
            if lockedAssetIDs.contains(id) {
                userLockedGroupAssetIDs.insert(id)
            } else {
                userLockedGroupAssetIDs.remove(id)
            }
        }

        if let masterRekey {
            rekeyMergedMasterState(from: masterRekey.from, to: masterRekey.to)
            if let restoreExcludedSlices {
                excludedFocusSliceIDs[masterRekey.to] = restoreExcludedSlices
            }
        }

        do {
            isUpdatingMultiSelectionInternally = true
            defer { isUpdatingMultiSelectionInternally = false }
            let liveSelectedGroupID = selection.selectedGroupID.flatMap { groupIndexByID[$0] != nil ? $0 : nil }
            let liveSelectedGroupIDs = selection.selectedGroupIDs.filter { groupIndexByID[$0] != nil }
            let liveAnchorID = selection.groupSelectionAnchorID.flatMap { groupIndexByID[$0] != nil ? $0 : nil }
            selectedGroupID = liveSelectedGroupID
            if let nextAssetID = selection.selectedAssetID, assetIndexByID[nextAssetID] != nil {
                if selectedAssetID != nextAssetID {
                    selectAsset(id: nextAssetID)
                }
            } else {
                selectedAssetID = selection.selectedAssetID
            }
            selectedGroupID = liveSelectedGroupID
            selectedGroupIDs = liveSelectedGroupIDs
            groupSelectionAnchorID = liveAnchorID
        }

        if let scoreGroupID = scoreIfUnrankedBurstGroupID,
           selectedGroupID == scoreGroupID,
           let grp = group(forID: scoreGroupID),
           grp.kind == .burst,
           grp.recommendedAssetID == nil {
            ensureSelectedGroupScoredIfNeeded()
        }

        showTransientHUD(hudMessage)
        persistFeedbackAndBatchWrites(batchWrites: batchWrites, feedbackRecords: [])

        let inverseMasterRekey: (from: String, to: String)? = masterRekey.map { ($0.to, $0.from) }
        let inverseRemovedIDs = Set(sortedInserted.map(\.id))

        undoManager.setActionName(actionName)
        undoManager.registerUndo(withTarget: self) { target in
            let nextHUD = target.undoManager.isRedoing ? redoHUDMessage : undoHUDMessage
            target.applyGroupTopologyTransition(
                removedGroupIDs: inverseRemovedIDs,
                insertedGroups: previousRemovedGroups,
                orderedAssetIDs: orderedAssetIDs,
                assetStates: previousAssetStates,
                lockedAssetIDs: previousLockedAssetIDs,
                masterRekey: inverseMasterRekey,
                restoreExcludedSlices: capturedExcludedSlices,
                selection: previousSelection,
                actionName: actionName,
                hudMessage: nextHUD,
                undoHUDMessage: undoHUDMessage,
                redoHUDMessage: redoHUDMessage,
                scoreIfUnrankedBurstGroupID: nil
            )
        }
    }

    /// Flags a wildlife species misidentification on `asset` (and optionally its owning group),
    /// clearing the wildlife ID when `correctedSpecies` is `nil`/blank or updating to `correctedSpecies`
    /// (promoting a matching alternative `SpeciesCandidate` when present), with Undo/Redo,
    /// `SidecarCatalog` persistence, and `ClassificationFeedbackRecord` logging.
    ///
    /// Args:
    ///   asset: Target `PhotoAsset` whose wildlife prediction is being corrected or cleared.
    ///   correctedSpecies: Corrected species name, or `nil`/empty to mark as `"Not Wildlife"`.
    ///   applyToGroup: When `true` (default), applies the correction to every photo in the owning group.
    ///   note: Optional diagnostic or user note logged alongside the feedback record.
    public func flagWildlifeMisidentification(
        for asset: PhotoAsset,
        correctedSpecies: String?,
        applyToGroup: Bool = true,
        note: String? = nil
    ) {
        let targetIDs: [String]
        if applyToGroup,
           let groupID = owningGroupIDByAssetID[asset.id],
           let grp = group(forID: groupID),
           !grp.assetIDs.isEmpty {
            targetIDs = grp.assetIDs.contains(asset.id) ? grp.assetIDs : (grp.assetIDs + [asset.id])
        } else {
            targetIDs = [asset.id]
        }

        let currentAsset = self.asset(forID: asset.id) ?? asset
        let existingPrediction = speciesPredictions[asset.id]
        let predictedLabel = existingPrediction?.primary.commonName
            ?? currentAsset.speciesLabel
            ?? currentAsset.speciesFamily
            ?? "Unknown"

        let trimmed = correctedSpecies?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanName: String? = (trimmed?.isEmpty == false) ? trimmed : nil

        var previousSnapshots: [String: WildlifeCorrectionSnapshot] = [:]
        var nextSnapshots: [String: WildlifeCorrectionSnapshot] = [:]
        previousSnapshots.reserveCapacity(targetIDs.count)
        nextSnapshots.reserveCapacity(targetIDs.count)

        let correctedValue: String
        let hudMessage: String
        let actionName: String
        let shouldClearHighlight: Bool

        if let cleanName {
            let matchedAlt = existingPrediction?.alternatives.first {
                $0.commonName.caseInsensitiveCompare(cleanName) == .orderedSame
            }
            let promotedPrediction: SpeciesPrediction?
            let promotedSiblingPrediction: SpeciesPrediction?
            let resolvedLabel: String
            let resolvedFamily: String?

            if let matchedAlt, let existingPrediction {
                var remaining = existingPrediction.alternatives.filter { $0.id != matchedAlt.id }
                remaining.insert(existingPrediction.primary, at: 0)
                let preservedBox = existingPrediction.subjectBoundingBox ?? currentAsset.subjectBoundingBox
                promotedPrediction = SpeciesPrediction(
                    primary: matchedAlt,
                    alternatives: remaining,
                    hasOverconfidenceWarning: false,
                    isOutOfRangeOrCaptiveWarning: existingPrediction.isOutOfRangeOrCaptiveWarning,
                    diagnosticNote: "Corrected manually by user.",
                    isOnlineVerified: existingPrediction.isOnlineVerified,
                    subjectBoundingBox: matchedAlt.isWildlife ? preservedBox : nil
                )
                promotedSiblingPrediction = SpeciesPrediction(
                    primary: matchedAlt,
                    alternatives: remaining,
                    hasOverconfidenceWarning: false,
                    isOutOfRangeOrCaptiveWarning: existingPrediction.isOutOfRangeOrCaptiveWarning,
                    diagnosticNote: "Corrected manually by user.",
                    isOnlineVerified: existingPrediction.isOnlineVerified,
                    subjectBoundingBox: nil
                )
                resolvedLabel = matchedAlt.commonName
                if let fam = matchedAlt.familyName, !fam.isEmpty {
                    resolvedFamily = fam
                } else if matchedAlt.rank == .family {
                    let fam = matchedAlt.scientificName.isEmpty ? matchedAlt.commonName : matchedAlt.scientificName
                    resolvedFamily = fam.isEmpty ? nil : fam
                } else {
                    resolvedFamily = nil
                }
            } else {
                promotedPrediction = nil
                promotedSiblingPrediction = nil
                resolvedLabel = cleanName
                resolvedFamily = nil
            }

            correctedValue = cleanName
            hudMessage = "Corrected to \(cleanName)"
            actionName = "Correct Species to \(cleanName)"
            shouldClearHighlight = false

            for id in targetIDs {
                let existing = self.asset(forID: id)
                let isPrimary = (id == asset.id)
                previousSnapshots[id] = WildlifeCorrectionSnapshot(
                    label: existing?.speciesLabel,
                    family: existing?.speciesFamily,
                    scanned: existing?.wildlifeScanCompleted ?? false,
                    prediction: speciesPredictions[id],
                    subjectBox: existing?.subjectBoundingBox,
                    updateSubjectBox: false
                )
                nextSnapshots[id] = WildlifeCorrectionSnapshot(
                    label: resolvedLabel,
                    family: resolvedFamily,
                    scanned: true,
                    prediction: isPrimary ? promotedPrediction : promotedSiblingPrediction,
                    subjectBox: existing?.subjectBoundingBox,
                    updateSubjectBox: false
                )
            }
        } else {
            correctedValue = "Not Wildlife"
            hudMessage = "Flagged: Cleared Wildlife ID"
            actionName = "Clear Wildlife ID"
            shouldClearHighlight = true

            for id in targetIDs {
                let existing = self.asset(forID: id)
                previousSnapshots[id] = WildlifeCorrectionSnapshot(
                    label: existing?.speciesLabel,
                    family: existing?.speciesFamily,
                    scanned: existing?.wildlifeScanCompleted ?? false,
                    prediction: speciesPredictions[id],
                    subjectBox: existing?.subjectBoundingBox,
                    updateSubjectBox: true
                )
                nextSnapshots[id] = WildlifeCorrectionSnapshot(
                    label: nil,
                    family: nil,
                    scanned: true,
                    prediction: nil,
                    subjectBox: nil,
                    updateSubjectBox: true
                )
            }
        }

        let feedback = ClassificationFeedbackRecord(
            kind: .wildlifeSpecies,
            assetIDs: targetIDs,
            predictedValue: predictedLabel,
            correctedValue: correctedValue,
            focalLengthMM: currentAsset.metadata.focalLengthMM,
            frameCount: targetIDs.count,
            note: note
        )

        applyWildlifeMisidentificationSnapshots(
            orderedIDs: targetIDs,
            next: nextSnapshots,
            previous: previousSnapshots,
            clearHighlight: shouldClearHighlight,
            actionName: actionName,
            hudMessage: hudMessage,
            feedbackRecord: feedback
        )
    }

    private func applyWildlifeMisidentificationSnapshots(
        orderedIDs: [String],
        next: [String: WildlifeCorrectionSnapshot],
        previous: [String: WildlifeCorrectionSnapshot],
        clearHighlight: Bool,
        actionName: String,
        hudMessage: String,
        feedbackRecord: ClassificationFeedbackRecord?
    ) {
        var batchWrites: [CatalogBatchWrite] = []
        batchWrites.reserveCapacity(orderedIDs.count)

        mutateAssetsInPlace(ids: orderedIDs, invalidatesFilters: true) { item in
            guard let snap = next[item.id] else { return }
            item.speciesLabel = snap.label
            item.speciesFamily = snap.family
            item.wildlifeScanCompleted = snap.scanned
            if snap.updateSubjectBox {
                item.subjectBoundingBox = snap.subjectBox
            }
            batchWrites.append(
                CatalogBatchWrite(
                    assetID: item.id,
                    speciesUpdate: .set(snap.label),
                    familyUpdate: .set(snap.family),
                    wildlifeScannedUpdate: .set(snap.scanned),
                    subjectBBoxUpdate: snap.updateSubjectBox ? .set(snap.subjectBox) : .unchanged
                )
            )
        }

        var predictionUpdates: [String: SpeciesPrediction?] = [:]
        predictionUpdates.reserveCapacity(orderedIDs.count)
        for id in orderedIDs {
            if let snap = next[id] {
                predictionUpdates[id] = snap.prediction
            }
        }
        applySpeciesPredictionUpdates(predictionUpdates)

        if clearHighlight {
            isSubjectHighlightActive = false
            if let currentID = selectedAssetID, next[currentID] != nil {
                activeSubjectBoundingBox = nil
            }
        } else if let currentID = selectedAssetID, next[currentID] != nil {
            activeSubjectBoundingBox = resolvedSubjectBoundingBox(for: asset(forID: currentID))
        }

        showTransientHUD(hudMessage)
        persistFeedbackAndBatchWrites(
            batchWrites: batchWrites,
            feedbackRecords: feedbackRecord.map { [$0] } ?? []
        )

        undoManager.setActionName(actionName)
        undoManager.registerUndo(withTarget: self) { target in
            target.applyWildlifeMisidentificationSnapshots(
                orderedIDs: orderedIDs,
                next: previous,
                previous: next,
                clearHighlight: false,
                actionName: actionName,
                hudMessage: "Undid \(actionName)",
                feedbackRecord: nil
            )
        }
    }

    /// Presents a native macOS `NSSavePanel` and exports all logged classification feedback
    /// entries from `SidecarCatalog` as pretty-printed JSON.
    public func promptExportClassificationFeedback() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "kestrel-classification-feedback.json"
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        panel.prompt = "Export JSON"
        panel.message = "Export saved group and wildlife misidentification feedback as JSON."

        guard panel.runModal() == .OK, let destinationURL = panel.url else { return }

        Task { [weak self] in
            guard let self else { return }
            do {
                let activeCatalog = try await self.resolveCatalog()
                let count = try await activeCatalog.exportClassificationFeedbackJSON(to: destinationURL)
                self.showTransientHUD("Exported \(count) Feedback Records")
            } catch {
                Self.logger.error("Failed to export classification feedback: \(error.localizedDescription)")
                self.errorMessage = "Could not export feedback JSON: \(error.localizedDescription)"
            }
        }
    }

    /// Records a single structured `ClassificationFeedbackRecord` to `SidecarCatalog` and updates `savedFeedbackCount`.
    ///
    /// Args:
    ///   record: Feedback entry describing predicted vs. user-corrected classification.
    func recordClassificationFeedback(_ record: ClassificationFeedbackRecord) {
        persistFeedbackAndBatchWrites(batchWrites: [], feedbackRecords: [record])
    }

    private func persistFeedbackAndBatchWrites(
        batchWrites: [CatalogBatchWrite],
        feedbackRecords: [ClassificationFeedbackRecord]
    ) {
        guard !batchWrites.isEmpty || !feedbackRecords.isEmpty else { return }
        if !feedbackRecords.isEmpty {
            savedFeedbackCount += feedbackRecords.count
            pendingFeedbackTaskCount += 1
        }
        let hasFeedback = !feedbackRecords.isEmpty

        Task { [weak self] in
            guard let self else { return }
            defer {
                if hasFeedback {
                    self.pendingFeedbackTaskCount = max(0, self.pendingFeedbackTaskCount - 1)
                }
            }
            do {
                let activeCatalog = try await self.resolveCatalog()
                if !batchWrites.isEmpty {
                    try await activeCatalog.saveStatesBatch(batchWrites)
                }
                for record in feedbackRecords {
                    try await activeCatalog.recordClassificationFeedback(record)
                }
                if hasFeedback,
                   self.pendingFeedbackTaskCount == 1,
                   let persistedCount = try? await activeCatalog.classificationFeedbackCount() {
                    self.savedFeedbackCount = persistedCount
                }
            } catch is CancellationError {
                return
            } catch {
                Self.logger.error("Failed to persist classification feedback: \(error.localizedDescription)")
                self.presentPersistenceError("Could not save changes to catalog: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Loupe Wildlife Subject Highlight & On-Demand Subject Box Detection

    /// Resolves the top-left normalized `[0, 1]` wildlife subject bounding box for `asset`,
    /// preferring an in-memory `SpeciesPrediction` box before falling back to the persisted `PhotoAsset` box.
    ///
    /// Args:
    ///   asset: Target `PhotoAsset` to inspect.
    ///
    /// Returns:
    ///   Top-left normalized `[0, 1]` `NormalizedBoundingBox`, or `nil` when not yet detected.
    public func resolvedSubjectBoundingBox(for asset: PhotoAsset?) -> NormalizedBoundingBox? {
        guard let asset else { return nil }
        if asset.id == selectedAssetID, let active = activeSubjectBoundingBox {
            return active
        }
        return speciesPredictions[asset.id]?.subjectBoundingBox ?? asset.subjectBoundingBox
    }

    /// Toggles the Loupe animal bounding-box and species callout overlay for `target` (defaulting to
    /// `selectedAsset`), entering single-photo `Loupe` view if needed and lazily detecting or tightening
    /// the subject bounding box on a high-detail preview when needed.
    ///
    /// Args:
    ///   target: Optional `PhotoAsset` to highlight (defaults to `selectedAsset`).
    ///
    /// Note:
    ///   Designed to follow Apple's Human Interface Guidelines
    ///   (https://developer.apple.com/design/human-interface-guidelines) for non-modal canvas callouts.
    public func toggleSubjectHighlight(for target: PhotoAsset? = nil) {
        guard let asset = target ?? selectedAsset else { return }
        guard hasWildlifeSpecies(for: asset) else { return }

        if isCompareModeActive {
            isCompareModeActive = false
        }
        if selectedAssetID != asset.id {
            selectAsset(id: asset.id)
        }
        if workspaceMode != .loupe {
            workspaceMode = .loupe
        }
        isSubjectHighlightActive.toggle()
        if isSubjectHighlightActive {
            let latest = self.asset(forID: asset.id) ?? asset
            activeSubjectBoundingBox = speciesPredictions[latest.id]?.subjectBoundingBox ?? latest.subjectBoundingBox
            ensureSubjectBoundingBoxDetectedIfNeeded(for: latest)
        } else {
            subjectBoxDetectionTask?.cancel()
            subjectBoxDetectionTask = nil
            activeSubjectBoxTaskID = nil
            isDetectingSubjectBox = false
        }
    }

    func hasWildlifeSpecies(for asset: PhotoAsset) -> Bool {
        if speciesPredictions[asset.id]?.primary.isWildlife == true {
            return true
        }
        return !(asset.speciesLabel ?? "").isEmpty || !(asset.speciesFamily ?? "").isEmpty
    }

    private static func isOverlyBroadSubjectBox(_ box: NormalizedBoundingBox) -> Bool {
        box.width >= 0.94 || box.height >= 0.94 || (box.width * box.height) >= 0.84
    }

    private func ensureSubjectBoundingBoxDetectedIfNeeded(for asset: PhotoAsset) {
        guard hasWildlifeSpecies(for: asset) else {
            subjectBoxDetectionTask?.cancel()
            subjectBoxDetectionTask = nil
            activeSubjectBoxTaskID = nil
            isDetectingSubjectBox = false
            activeSubjectBoundingBox = nil
            return
        }

        let existingBox = speciesPredictions[asset.id]?.subjectBoundingBox ?? asset.subjectBoundingBox
        if selectedAssetID == asset.id {
            activeSubjectBoundingBox = existingBox
        }

        let needsTightRefinement: Bool
        if let existingBox {
            needsTightRefinement = Self.isOverlyBroadSubjectBox(existingBox)
                && !refinedSubjectBoxAssetIDs.contains(asset.id)
        } else {
            needsTightRefinement = true
        }

        guard needsTightRefinement else {
            isDetectingSubjectBox = false
            return
        }

        subjectBoxDetectionTask?.cancel()
        let gen = sourceGeneration
        let assetID = asset.id
        let taskID = UUID()
        activeSubjectBoxTaskID = taskID
        isDetectingSubjectBox = (existingBox == nil)

        let candidatePreview: CGImage? = (activeFrameAssetID == assetID ? activeFrame?.previewCGImage : nil)
            ?? (selectedAssetID == assetID ? activeFallbackImage : nil)
            ?? thumbnails[assetID]
        // Only reuse an in-memory preview directly if its longest edge is >= 512 px; otherwise request
        // a crisp 768 px non-degraded thumbnail so Vision detects tight animal bounds instead of full-frame blur.
        let highDetailPreview: CGImage?
        if let candidatePreview, max(candidatePreview.width, candidatePreview.height) >= 512 {
            highDetailPreview = candidatePreview
        } else {
            highDetailPreview = nil
        }
        let photoSource = services.photoSource
        let speciesService = services.speciesID

        subjectBoxDetectionTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.activeSubjectBoxTaskID == taskID {
                    self.isDetectingSubjectBox = false
                    self.activeSubjectBoxTaskID = nil
                }
            }

            let preview: CGImage?
            if let highDetailPreview {
                preview = highDetailPreview
            } else if let sharpThumb = try? await photoSource.loadThumbnail(
                for: asset,
                maxPixelSize: 768,
                fastFormat: false,
                allowNetworkAccess: true
            ) {
                preview = sharpThumb
            } else if let candidatePreview {
                preview = candidatePreview
            } else {
                preview = try? await photoSource.loadThumbnail(
                    for: asset,
                    maxPixelSize: 640,
                    fastFormat: true,
                    allowNetworkAccess: true
                )
            }

            guard let preview,
                  !Task.isCancelled,
                  self.sourceGeneration == gen,
                  self.activeSubjectBoxTaskID == taskID else {
                return
            }

            let detected = await speciesService.detectPrimarySubjectBox(in: preview)
            guard !Task.isCancelled,
                  self.sourceGeneration == gen,
                  self.activeSubjectBoxTaskID == taskID,
                  let detected else {
                return
            }

            self.refinedSubjectBoxAssetIDs.insert(assetID)
            self.mutateAssetsInPlace(ids: [assetID], invalidatesFilters: false) { item in
                item.subjectBoundingBox = detected
            }
            if var pred = self.speciesPredictions[assetID] {
                pred = SpeciesPrediction(
                    primary: pred.primary,
                    alternatives: pred.alternatives,
                    hasOverconfidenceWarning: pred.hasOverconfidenceWarning,
                    isOutOfRangeOrCaptiveWarning: pred.isOutOfRangeOrCaptiveWarning,
                    diagnosticNote: pred.diagnosticNote,
                    isOnlineVerified: pred.isOnlineVerified,
                    subjectBoundingBox: detected
                )
                self.applySpeciesPredictionUpdates([assetID: pred])
            }
            if self.selectedAssetID == assetID {
                self.activeSubjectBoundingBox = detected
            }

            do {
                let activeCatalog = try await self.resolveCatalog()
                let write = CatalogBatchWrite(
                    assetID: assetID,
                    subjectBBoxUpdate: .set(detected)
                )
                try await activeCatalog.saveStatesBatch([write])
            } catch is CancellationError {
                return
            } catch {
                Self.logger.error("Failed persisting subject bounding box for \(assetID): \(error.localizedDescription)")
            }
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

    /// Number of unscanned photo groups eligible for batch wildlife identification (`O(1)` memoized).
    public var unscannedWildlifeGroupCount: Int {
        _ = (
            assets.count,
            groups.count,
            groupFilter,
            searchQuery,
            speciesFilterLabel,
            speciesFamilyFilterLabel,
            insightsDrilldownFilter,
            speciesPredictions.count
        )
        if let cached = cachedUnscannedWildlifeGroupCount {
            return cached
        }
        let lookup = assetsByIDSnapshot
        let filteredPool = filteredGroups
        let filteredUnscanned = filteredPool.reduce(into: 0) { count, grp in
            if !isGroupWildlifeScanned(grp, lookup: lookup) { count += 1 }
        }
        let resolved: Int
        if filteredUnscanned > 0 || (speciesFilterLabel == nil && speciesFamilyFilterLabel == nil) {
            resolved = filteredUnscanned
        } else {
            resolved = groups.reduce(into: 0) { count, grp in
                if !isGroupWildlifeScanned(grp, lookup: lookup) { count += 1 }
            }
        }
        cachedUnscannedWildlifeGroupCount = resolved
        return resolved
    }

    /// Cancels any active batch wildlife identification scan.
    public func cancelWildlifeScan() {
        wildlifeScanTask?.cancel()
        wildlifeScanTask = nil
        activeWildlifeScanID = nil
        activeWildlifeScanIsManual = false
        isScanningWildlife = false
        wildlifeScanEstimatedSecondsRemaining = nil
        showWildlifeProgressPopover = false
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
        let targetAssetIDs = Array(Set(targetGroups.flatMap(\.assetIDs)))
        guard !targetAssetIDs.isEmpty else { return }

        var resetWrites: [CatalogBatchWrite] = []
        resetWrites.reserveCapacity(targetAssetIDs.count)
        var predictionClears: [String: SpeciesPrediction?] = [:]

        mutateAssetsInPlace(ids: targetAssetIDs, invalidatesFilters: true) { asset in
            asset.wildlifeScanCompleted = false
            asset.speciesLabel = nil
            asset.speciesFamily = nil
            asset.subjectBoundingBox = nil
            resetWrites.append(
                CatalogBatchWrite(
                    assetID: asset.id,
                    speciesUpdate: .set(nil),
                    familyUpdate: .set(nil),
                    wildlifeScannedUpdate: .set(false),
                    subjectBBoxUpdate: .set(nil)
                )
            )
            if speciesPredictions[asset.id] != nil {
                predictionClears[asset.id] = nil
            }
        }
        if !predictionClears.isEmpty {
            applySpeciesPredictionUpdates(predictionClears)
        }

        if !resetWrites.isEmpty {
            let previousResetTask = wildlifeResetPersistenceTask
            wildlifeResetPersistenceTask = Task { [weak self] in
                _ = await previousResetTask?.value
                guard let self else { return }
                do {
                    let activeCatalog = try await self.resolveCatalog()
                    try await activeCatalog.saveStatesBatch(resetWrites)
                } catch is CancellationError {
                    return
                } catch {
                    Self.logger.error("Failed persisting wildlife rescan reset: \(error.localizedDescription)")
                    self.presentPersistenceError("Could not reset wildlife labels in catalog: \(error.localizedDescription)")
                }
            }
        }
        scanUnscannedWildlife(automaticBackground: false)
    }

    private nonisolated static func loadWildlifeScanPreview(
        for keyAsset: PhotoAsset,
        photoSource: any PhotoSourceService,
        automaticBackground: Bool
    ) async -> CGImage? {
        var tinyFastFallback: CGImage?
        if let fast = try? await photoSource.loadThumbnail(
            for: keyAsset,
            maxPixelSize: 768,
            fastFormat: true,
            allowNetworkAccess: false
        ) {
            if max(fast.width, fast.height) >= 224 {
                return fast
            }
            tinyFastFallback = fast
        }
        if Task.isCancelled { return nil }

        for attempt in 0..<2 {
            if Task.isCancelled { return nil }
            do {
                return try await photoSource.loadThumbnail(
                    for: keyAsset,
                    maxPixelSize: 1024,
                    fastFormat: false,
                    allowNetworkAccess: !automaticBackground
                )
            } catch is CancellationError {
                return nil
            } catch {
                if Task.isCancelled { return nil }
                if attempt == 0 && !automaticBackground {
                    try? await Task.sleep(for: .milliseconds(15))
                    continue
                }
                return tinyFastFallback
            }
        }
        return tinyFastFallback
    }

    /// Scans unscanned photo groups newest-first using a 3-ahead producer–consumer preview prefetch
    /// pipeline and coalesced `250 ms` UI/SQLite commits, running one keyframe wildlife classification
    /// per group and propagating wildlife species & family labels across member frames while marking
    /// non-wildlife groups as scanned so they are never tagged or re-scanned.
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
        activeWildlifeScanIsManual = !automaticBackground
        isScanningWildlife = true
        wildlifeScanTotalCount = targets.count
        wildlifeScanCompletedCount = 0
        wildlifeScanEstimatedSecondsRemaining = nil
        wildlifeScanSightingsFoundCount = 0

        let photoSource = services.photoSource
        let speciesService = services.speciesID

        wildlifeScanTask = Task { [weak self] in
            guard let self else { return }
            let prefetchAheadCount = 3
            var prefetchTasks: [Int: Task<CGImage?, Never>] = [:]
            prefetchTasks.reserveCapacity(prefetchAheadCount + 1)

            defer {
                for task in prefetchTasks.values {
                    task.cancel()
                }
                prefetchTasks.removeAll()
                if self.activeWildlifeScanID == scanID {
                    self.isScanningWildlife = false
                    self.activeWildlifeScanID = nil
                    self.activeWildlifeScanIsManual = false
                    self.wildlifeScanEstimatedSecondsRemaining = nil
                    self.showWildlifeProgressPopover = false
                }
            }

            _ = await self.wildlifeResetPersistenceTask?.value
            let activeCatalog = try? await self.resolveCatalog()
            var emaSeconds: Double?

            struct PendingWildlifeGroupResult {
                let memberIDs: [String]
                let keyAssetID: String
                let isWildlife: Bool
                let prediction: SpeciesPrediction
                let resolvedFamily: String?
            }

            var pendingGroupResults: [PendingWildlifeGroupResult] = []
            pendingGroupResults.reserveCapacity(8)
            var lastCommitTime = CFAbsoluteTimeGetCurrent()

            @MainActor
            func schedulePrefetch(for index: Int) {
                guard targets.indices.contains(index), prefetchTasks[index] == nil else { return }
                guard let group = self.group(forID: targets[index].id) else { return }
                guard !self.isGroupWildlifeScanned(group, lookup: self.assetsByIDSnapshot),
                      let keyID = group.primaryAssetID ?? group.assetIDs.first,
                      let keyAsset = self.asset(forID: keyID) else {
                    return
                }
                let priority: TaskPriority = automaticBackground ? .utility : .userInitiated
                prefetchTasks[index] = Task.detached(priority: priority) {
                    await KestrelAppState.loadWildlifeScanPreview(
                        for: keyAsset,
                        photoSource: photoSource,
                        automaticBackground: automaticBackground
                    )
                }
            }

            @MainActor
            func flushPendingGroupResults() async {
                guard !pendingGroupResults.isEmpty else { return }
                let batch = pendingGroupResults
                pendingGroupResults.removeAll(keepingCapacity: true)
                lastCommitTime = CFAbsoluteTimeGetCurrent()

                guard self.sourceGeneration == gen,
                      self.activeWildlifeScanID == scanID else {
                    return
                }

                struct AssetCommitPayload {
                    let isWildlife: Bool
                    let speciesLabel: String?
                    let speciesFamily: String?
                    let subjectBox: NormalizedBoundingBox?
                    let isKeyAsset: Bool
                }

                var updatesByAssetID: [String: AssetCommitPayload] = [:]
                var orderedAssetIDs: [String] = []
                var predUpdates: [String: SpeciesPrediction?] = [:]

                for entry in batch {
                    let siblingPrediction: SpeciesPrediction? = entry.isWildlife
                        ? SpeciesPrediction(
                            primary: entry.prediction.primary,
                            alternatives: entry.prediction.alternatives,
                            hasOverconfidenceWarning: entry.prediction.hasOverconfidenceWarning,
                            isOutOfRangeOrCaptiveWarning: entry.prediction.isOutOfRangeOrCaptiveWarning,
                            diagnosticNote: entry.prediction.diagnosticNote,
                            isOnlineVerified: entry.prediction.isOnlineVerified,
                            subjectBoundingBox: nil
                        )
                        : nil

                    for memberID in entry.memberIDs {
                        let isKey = (memberID == entry.keyAssetID)
                        if updatesByAssetID[memberID] == nil {
                            orderedAssetIDs.append(memberID)
                        }
                        updatesByAssetID[memberID] = AssetCommitPayload(
                            isWildlife: entry.isWildlife,
                            speciesLabel: entry.isWildlife ? entry.prediction.primary.commonName : nil,
                            speciesFamily: entry.isWildlife ? entry.resolvedFamily : nil,
                            subjectBox: (isKey && entry.isWildlife) ? entry.prediction.subjectBoundingBox : nil,
                            isKeyAsset: isKey
                        )
                        if entry.isWildlife, self.assetIndexByID[memberID] != nil {
                            predUpdates[memberID] = isKey ? entry.prediction : siblingPrediction
                        }
                    }
                }

                var batchWrites: [CatalogBatchWrite] = []
                batchWrites.reserveCapacity(orderedAssetIDs.count)

                self.mutateAssetsInPlace(ids: orderedAssetIDs, invalidatesFilters: true) { asset in
                    guard let payload = updatesByAssetID[asset.id] else { return }
                    asset.wildlifeScanCompleted = true
                    if payload.isWildlife {
                        asset.speciesLabel = payload.speciesLabel
                        asset.speciesFamily = payload.speciesFamily
                    }
                    if payload.isKeyAsset {
                        asset.subjectBoundingBox = payload.isWildlife ? payload.subjectBox : nil
                    }
                    batchWrites.append(
                        CatalogBatchWrite(
                            assetID: asset.id,
                            speciesUpdate: payload.isWildlife ? .set(payload.speciesLabel) : .unchanged,
                            familyUpdate: payload.isWildlife ? .set(payload.speciesFamily) : .unchanged,
                            wildlifeScannedUpdate: .set(true),
                            subjectBBoxUpdate: (payload.isKeyAsset && payload.isWildlife)
                                ? .set(payload.subjectBox)
                                : .unchanged
                        )
                    )
                }

                if !predUpdates.isEmpty {
                    self.applySpeciesPredictionUpdates(predUpdates)
                }

                if let activeCatalog, !batchWrites.isEmpty {
                    do {
                        try await activeCatalog.saveStatesBatch(batchWrites)
                    } catch is CancellationError {
                        return
                    } catch {
                        Self.logger.error("Failed persisting wildlife scan batch: \(error.localizedDescription)")
                    }
                }
            }

            // Prime the initial 3-ahead producer window before entering the consumer loop.
            let initialPrefetchEnd = min(targets.count, prefetchAheadCount + 1)
            for prefetchIdx in 0..<initialPrefetchEnd {
                schedulePrefetch(for: prefetchIdx)
            }

            for idx in targets.indices {
                guard self.sourceGeneration == gen,
                      self.activeWildlifeScanID == scanID,
                      !Task.isCancelled else { break }

                if idx + 1 < targets.count {
                    let windowUpper = min(idx + prefetchAheadCount, targets.count - 1)
                    for aheadIdx in (idx + 1)...windowUpper {
                        schedulePrefetch(for: aheadIdx)
                    }
                }

                let targetGroup = targets[idx]
                let prefetchedTask = prefetchTasks.removeValue(forKey: idx)
                guard let currentGroup = self.group(forID: targetGroup.id) else {
                    prefetchedTask?.cancel()
                    emaSeconds = self.recordWildlifeScanStep(
                        totalTargets: targets.count,
                        emaSeconds: emaSeconds,
                        stepStart: nil,
                        measured: false
                    )
                    continue
                }
                if self.isGroupWildlifeScanned(currentGroup, lookup: self.assetsByIDSnapshot) {
                    prefetchedTask?.cancel()
                    emaSeconds = self.recordWildlifeScanStep(
                        totalTargets: targets.count,
                        emaSeconds: emaSeconds,
                        stepStart: nil,
                        measured: false
                    )
                    continue
                }

                guard let keyAssetID = currentGroup.primaryAssetID ?? currentGroup.assetIDs.first,
                      let keyAsset = self.asset(forID: keyAssetID) else {
                    prefetchedTask?.cancel()
                    emaSeconds = self.recordWildlifeScanStep(
                        totalTargets: targets.count,
                        emaSeconds: emaSeconds,
                        stepStart: nil,
                        measured: false
                    )
                    continue
                }

                let stepStart = CFAbsoluteTimeGetCurrent()

                let resolvedPreview: CGImage?
                if let prefetchedTask {
                    resolvedPreview = await prefetchedTask.value
                } else {
                    let priority: TaskPriority = automaticBackground ? .utility : .userInitiated
                    resolvedPreview = await Task.detached(priority: priority) {
                        await KestrelAppState.loadWildlifeScanPreview(
                            for: keyAsset,
                            photoSource: photoSource,
                            automaticBackground: automaticBackground
                        )
                    }.value
                }

                guard self.sourceGeneration == gen,
                      self.activeWildlifeScanID == scanID,
                      !Task.isCancelled else { break }

                let preview: CGImage
                if let loadedPreview = resolvedPreview {
                    preview = loadedPreview
                } else if !automaticBackground, let cached = self.thumbnails[keyAsset.id] {
                    preview = cached
                } else {
                    emaSeconds = self.recordWildlifeScanStep(
                        totalTargets: targets.count,
                        emaSeconds: emaSeconds,
                        stepStart: nil,
                        measured: false
                    )
                    await Task.yield()
                    continue
                }

                guard self.sourceGeneration == gen,
                      self.activeWildlifeScanID == scanID,
                      !Task.isCancelled else { break }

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
                    if Task.isCancelled || self.sourceGeneration != gen || self.activeWildlifeScanID != scanID {
                        break
                    }
                    emaSeconds = self.recordWildlifeScanStep(
                        totalTargets: targets.count,
                        emaSeconds: emaSeconds,
                        stepStart: nil,
                        measured: false
                    )
                    await Task.yield()
                    continue
                } catch {
                    Self.logger.error("Wildlife scan failed for group \(currentGroup.id): \(error.localizedDescription)")
                    emaSeconds = self.recordWildlifeScanStep(
                        totalTargets: targets.count,
                        emaSeconds: emaSeconds,
                        stepStart: stepStart,
                        measured: true
                    )
                    await Task.yield()
                    continue
                }

                guard self.sourceGeneration == gen,
                      self.activeWildlifeScanID == scanID,
                      !Task.isCancelled else { break }

                let isWildlife = prediction.primary.isWildlife
                if isWildlife {
                    self.wildlifeScanSightingsFoundCount += 1
                }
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

                guard let liveGroup = self.group(forID: currentGroup.id),
                      liveGroup.assetIDs.contains(keyAsset.id) else {
                    emaSeconds = self.recordWildlifeScanStep(
                        totalTargets: targets.count,
                        emaSeconds: emaSeconds,
                        stepStart: stepStart,
                        measured: true
                    )
                    continue
                }

                pendingGroupResults.append(
                    PendingWildlifeGroupResult(
                        memberIDs: liveGroup.assetIDs,
                        keyAssetID: keyAsset.id,
                        isWildlife: isWildlife,
                        prediction: prediction,
                        resolvedFamily: resolvedFamily
                    )
                )

                emaSeconds = self.recordWildlifeScanStep(
                    totalTargets: targets.count,
                    emaSeconds: emaSeconds,
                    stepStart: stepStart,
                    measured: true
                )

                if pendingGroupResults.count >= 8 || (CFAbsoluteTimeGetCurrent() - lastCommitTime) >= 0.25 {
                    await flushPendingGroupResults()
                    await self.yieldForMemoryBackpressureIfNeeded()
                }
                await Task.yield()
            }

            await flushPendingGroupResults()

            if self.sourceGeneration == gen,
               self.activeWildlifeScanID == scanID,
               !Task.isCancelled,
               !automaticBackground {
                self.showTransientHUD("Wildlife Identification Complete")
            }
        }
    }

    private func recordWildlifeScanStep(
        totalTargets: Int,
        emaSeconds: Double?,
        stepStart: CFAbsoluteTime?,
        measured: Bool
    ) -> Double? {
        wildlifeScanCompletedCount += 1
        var updatedEMA = emaSeconds
        if measured, let stepStart {
            let stepSeconds = max(0.001, CFAbsoluteTimeGetCurrent() - stepStart)
            if let prev = updatedEMA {
                updatedEMA = 0.25 * stepSeconds + 0.75 * prev
            } else {
                updatedEMA = stepSeconds
            }
        }
        if let ema = updatedEMA {
            let remainingGroups = max(0, totalTargets - wildlifeScanCompletedCount)
            wildlifeScanEstimatedSecondsRemaining = ema * Double(remainingGroups)
        }
        return updatedEMA
    }

    // MARK: - True 1:1 Zoom Math

    public func resetViewportTransform() {
        zoomScale = 1.0
        panOffset = .zero
    }

    public func currentAspectFitScale() -> SIMD2<Float> {
        let rawViewW = Float(viewportDrawableSize.width)
        let rawViewH = Float(viewportDrawableSize.height)
        let viewW = (rawViewW.isFinite && rawViewW > 0) ? rawViewW : 1.0
        let viewH = (rawViewH.isFinite && rawViewH > 0) ? rawViewH : 1.0
        let viewAspect = viewW / viewH
        guard viewAspect.isFinite, viewAspect > 0 else { return SIMD2<Float>(1, 1) }

        let imgW: Float
        let imgH: Float
        if let frame = activeFrame, frame.pixelWidth > 0, frame.pixelHeight > 0 {
            imgW = Float(frame.pixelWidth)
            imgH = Float(frame.pixelHeight)
        } else if let asset = selectedAsset,
                  let mw = asset.metadata.pixelWidth,
                  let mh = asset.metadata.pixelHeight,
                  mw > 0, mh > 0 {
            imgW = Float(mw)
            imgH = Float(mh)
        } else {
            return SIMD2<Float>(1, 1)
        }

        let imgAspect = imgW / imgH
        guard imgAspect.isFinite, imgAspect > 0 else { return SIMD2<Float>(1, 1) }

        var fit = SIMD2<Float>(1, 1)
        if imgAspect > viewAspect {
            fit.y = viewAspect / imgAspect
        } else {
            fit.x = imgAspect / viewAspect
        }
        if !fit.x.isFinite || fit.x <= 0 || !fit.y.isFinite || fit.y <= 0 {
            return SIMD2<Float>(1, 1)
        }
        return fit
    }

    public func true100PercentZoomScale() -> Float {
        let rawDrawW = Float(viewportDrawableSize.width)
        let rawDrawH = Float(viewportDrawableSize.height)
        let drawW = (rawDrawW.isFinite && rawDrawW > 0) ? rawDrawW : 1.0
        let drawH = (rawDrawH.isFinite && rawDrawH > 0) ? rawDrawH : 1.0
        if let panoSize = activePanoramaNativeDimensions() {
            let viewAspect = drawW / drawH
            let imgAspect = Float(panoSize.width) / Float(panoSize.height)
            let fitX: Float = (imgAspect > viewAspect) ? 1.0 : (imgAspect / viewAspect)
            let fittedPixelW = max(1.0, drawW * fitX)
            return max(1.5, min(64.0, Float(panoSize.width) / fittedPixelW))
        }
        let fit = currentAspectFitScale()
        let nativeW: Float
        if let mw = selectedAsset?.metadata.pixelWidth, mw > 0 {
            nativeW = Float(mw)
        } else if let frame = activeFrame, frame.pixelWidth > 0 {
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

    /// Upgrades the active Loupe photo to full-sensor resolution (`> 4096 px`) with an instant
    /// `3840 px` zoom bridge (`~20 ms`) and foreground preemption so pinch-to-zoom and `1:1`
    /// inspection sharpen immediately before the full-sensor texture promotes seamlessly.
    ///
    /// When `zoomScale >= 1.45`, any in-flight non-full-sensor `#4k` decode is cancelled so Kestrel
    /// jumps straight to full-sensor RAW demosaicing instead of running two back-to-back demosaics.
    ///
    /// Note:
    ///   Follows Apple's Human Interface Guidelines (https://developer.apple.com/design/human-interface-guidelines)
    ///   for responsive progressive rendering during pinch-to-zoom and `1:1` inspection.
    public func upgradeToFullSensorIfNeeded() {
        let workflow = ContextualWorkflowController.shared(for: self)
        if let gid = selectedGroupID,
           workflow.isShowingMergedOverlay(for: gid, state: self) {
            return
        }
        if let linked = activeLinkedMergedMasterForSelectedAsset(),
           linked.kind == .panorama,
           workflow.panoramaPreviewMode(for: linked.masterID) == .alignmentMap
               || linked.tilePyramidDir != nil {
            return
        }

        guard let id = selectedAssetID,
              activeFrame?.isFullSensor != true,
              let asset = selectedAsset else { return }

        let maxMetaSide = max(asset.metadata.pixelWidth ?? 0, asset.metadata.pixelHeight ?? 0)
        let currentLongSide = activeFrame.map { max($0.pixelWidth, $0.pixelHeight) } ?? 0
        let needsWorking4KFirst = activeFrameAssetID != id || (activeFrame?.tier ?? .thumbnail) < .working4K

        // If dimensions are already known to fit within 4K (and we aren't waiting on unknown metadata), no full-sensor upgrade is needed.
        if maxMetaSide > 0 && maxMetaSide <= 4096 && currentLongSide < 4096 {
            return
        }
        if maxMetaSide == 0 && !needsWorking4KFirst && currentLongSide < 4096 {
            return
        }

        // Deduplicate concurrent zoom-gesture upgrade requests for the same asset.
        if fullSensorUpgradeAssetID == id, fullSensorUpgradeTask != nil {
            return
        }

        cancelFullSensorUpgradeTask()
        let upgradeToken = UUID()
        activeUpgradeToken = upgradeToken
        fullSensorUpgradeAssetID = id
        services.imageRenderer.prioritizeInteractiveDecode(for: id)

        // When zoomed in (`>= 1.45`), skip/cancel any non-full-sensor #4k decode and jump directly
        // to full-sensor after the 3840 px bridge; when zoomed gently (`< 1.45`), await #4k first.
        let shouldJumpDirectlyToFullSensor = zoomScale >= 1.45 && needsWorking4KFirst
        let working4KTask: Task<Void, Never>?
        if shouldJumpDirectlyToFullSensor {
            if decodeTaskAssetID == id {
                if decodeTaskIsFullSensor, let existingFull = decodeTask {
                    working4KTask = existingFull
                } else {
                    cancelDecodeTask()
                    working4KTask = nil
                }
            } else {
                working4KTask = nil
            }
        } else if needsWorking4KFirst {
            if decodeTaskAssetID == id, let existingDecode = decodeTask {
                working4KTask = existingDecode
            } else {
                loadFullResolution(for: id, fullSensorResolution: false, isRapidScrub: false)
                working4KTask = (decodeTaskAssetID == id) ? decodeTask : nil
            }
        } else {
            working4KTask = nil
        }

        let renderer = services.imageRenderer
        fullSensorUpgradeTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.activeUpgradeToken == upgradeToken {
                    self.activeUpgradeToken = nil
                    self.fullSensorUpgradeAssetID = nil
                    self.fullSensorUpgradeTask = nil
                }
            }

            // 1. Instant 3840 px zoom bridge (~20 ms) while full-sensor demosaic completes.
            let currentMaxSide = self.activeFrame.map { max($0.pixelWidth, $0.pixelHeight) } ?? 0
            if self.activeFrameAssetID != id
                || ((self.activeFrame?.tier ?? .thumbnail) < .working4K && currentMaxSide < 3200) {
                if let bridgeFrame = try? await renderer.decodeScrubPreviewFrame(for: asset, maxPixelSize: 3840),
                   !Task.isCancelled,
                   self.activeUpgradeToken == upgradeToken,
                   self.selectedAssetID == id {
                    let isAlreadyWorking4KOrBetter = self.activeFrameAssetID == id
                        && (self.activeFrame?.tier ?? .thumbnail) >= .working4K
                    if !isAlreadyWorking4KOrBetter {
                        let activePixels = (self.activeFrameAssetID == id)
                            ? (self.activeFrame.map { $0.pixelWidth * $0.pixelHeight } ?? 0)
                            : 0
                        let bridgePixels = bridgeFrame.pixelWidth * bridgeFrame.pixelHeight
                        if self.activeFrameAssetID != id || bridgePixels > activePixels {
                            self.activeFrame = bridgeFrame
                            self.activeFrameAssetID = id
                        }
                    }
                }
            }

            // 2. Await gentle #4k (or an already-running #full) decode if one is active.
            if let working4KTask,
               self.activeFrameAssetID != id || (self.activeFrame?.tier ?? .thumbnail) < .working4K {
                await working4KTask.value
            }

            guard !Task.isCancelled,
                  self.activeUpgradeToken == upgradeToken,
                  self.selectedAssetID == id,
                  self.activeFrame?.isFullSensor != true else {
                return
            }

            let latestAsset = self.asset(forID: id) ?? asset
            let latestMaxMetaSide = max(latestAsset.metadata.pixelWidth ?? 0, latestAsset.metadata.pixelHeight ?? 0)
            let latestLongSide = self.activeFrame.map { max($0.pixelWidth, $0.pixelHeight) } ?? 0
            guard latestMaxMetaSide > 4096
                || latestLongSide >= 4096
                || (latestMaxMetaSide == 0 && self.zoomScale >= 1.45) else {
                return
            }

            do {
                let fullDecoded = try await renderer.decodeFrame(
                    for: latestAsset,
                    fullSensor: true,
                    onDownloadProgress: nil
                )
                guard !Task.isCancelled,
                      self.activeUpgradeToken == upgradeToken,
                      self.selectedAssetID == id else { return }

                let pendingOpticalWrite = self.applyDecodedMetadataIfChanged(
                    updatedMetadata: fullDecoded.updatedMetadata,
                    resolvedFilename: fullDecoded.resolvedFilename,
                    assetID: id
                )
                self.activeFrame = fullDecoded.frame
                self.activeFrameAssetID = id
                self.downloadProgress = nil

                if let pendingOpticalWrite {
                    do {
                        let activeCatalog = try await self.resolveCatalog()
                        try await activeCatalog.saveStatesBatch([pendingOpticalWrite])
                    } catch is CancellationError {
                        return
                    } catch {
                        Self.logger.error("Failed persisting decoded EXIF metadata for \(id): \(error.localizedDescription)")
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                Self.logger.error("Full-sensor upgrade failed for \(id): \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Bounded Thumbnail Pipeline (LIFO Viewport Prioritization)

    /// Requests the primary thumbnail for a visible Gallery `PhotoGroup` and prefetches up to `28` upcoming
    /// groups in the active scroll direction (batch-resolving PhotoKit `PHAsset` proxies in a single query).
    ///
    /// Args:
    ///   group: Visible `PhotoGroup` whose tile just entered the Gallery viewport.
    public func requestGalleryGroupThumbnail(for group: PhotoGroup) {
        if let primaryID = group.primaryAssetID, let primary = asset(forID: primaryID) {
            requestThumbnailIfNeeded(for: primary, isPrefetch: false)
        }

        let visible = filteredGroups
        guard visible.count > 1 else { return }
        let indexMap = resolvedFilteredGroupIndexMap(for: visible)
        guard let groupIdx = indexMap[group.id] else { return }

        let direction = (groupIdx >= lastGalleryAppearedIndex) ? 1 : -1
        lastGalleryAppearedIndex = groupIdx

        guard abs(groupIdx - lastGalleryPrefetchAnchorIndex) >= 4 else { return }
        lastGalleryPrefetchAnchorIndex = groupIdx

        var lookaheadAssets: [PhotoAsset] = []
        lookaheadAssets.reserveCapacity(28)
        for step in 1...28 {
            let candidateIdx = groupIdx + (direction * step)
            guard visible.indices.contains(candidateIdx) else { break }
            if let pid = visible[candidateIdx].primaryAssetID,
               thumbnails[pid] == nil,
               stagedCompletedThumbnails[pid] == nil,
               let candidateAsset = asset(forID: pid) {
                lookaheadAssets.append(candidateAsset)
            }
        }

        guard !lookaheadAssets.isEmpty else { return }
        services.photoSource.prefetchGalleryAssets(lookaheadAssets)
        // Insert in reverse order at the front (bottom) of the LIFO stack so closer rows decode first
        // while any on-screen `.onAppear` tile (`isPrefetch: false`, appended to the top) always wins.
        for candidate in lookaheadAssets.reversed() {
            requestThumbnailIfNeeded(for: candidate, isPrefetch: true)
        }
    }

    /// Enqueues a bounded 2-stage LIFO thumbnail fetch (`360 px`) for `asset` if not already cached or in flight:
    /// Pass 1 loads local fast thumbnails (`< 2 ms` PhotoKit `ithmb` / embedded RAW JPEG, 16-way concurrent, zero network stalls),
    /// and Pass 2 upgrades small table micro-thumbnails or cloud-evicted assets asynchronously to full Retina sharpness.
    ///
    /// Args:
    ///   asset: `PhotoAsset` requiring a gallery, filmstrip, or map-pin thumbnail.
    ///   isPrefetch: When `true`, inserts at the low-priority bottom of the LIFO queue so visible tiles take precedence.
    public func requestThumbnailIfNeeded(for asset: PhotoAsset, isPrefetch: Bool = false) {
        if thumbnails[asset.id] != nil || stagedCompletedThumbnails[asset.id] != nil {
            if !isPrefetch {
                touchThumbnailLRU(asset.id)
            }
            return
        }
        guard thumbnailTasks[asset.id] == nil else {
            return
        }
        if let existingIdx = pendingThumbnailQueue.firstIndex(where: { $0.id == asset.id }) {
            if isPrefetch {
                return
            }
            pendingThumbnailQueue.remove(at: existingIdx)
        } else if pendingThumbnailQueue.count >= maxPendingThumbnails {
            if isPrefetch {
                return
            }
            // Drop oldest off-screen queued tile when scrolling rapidly across large 20,000+ photo libraries.
            pendingThumbnailQueue.removeFirst()
        }
        if isPrefetch {
            pendingThumbnailQueue.insert(asset, at: 0)
        } else {
            pendingThumbnailQueue.append(asset)
        }
        pumpThumbnailQueue()
    }

    private func pumpThumbnailQueue() {
        while thumbnailTasks.count < maxConcurrentThumbnailLoads, !pendingThumbnailQueue.isEmpty {
            // LIFO: serve the tiles currently on screen first after a rapid scroll jump.
            let asset = pendingThumbnailQueue.removeLast()
            guard thumbnails[asset.id] == nil,
                  stagedCompletedThumbnails[asset.id] == nil,
                  thumbnailTasks[asset.id] == nil else { continue }

            let photoSource = services.photoSource
            thumbnailTasks[asset.id] = Task {
                defer {
                    self.thumbnailTasks[asset.id] = nil
                    self.pumpThumbnailQueue()
                }
                do {
                    // Pass 1: Local-only fast thumbnail (< 2 ms PhotoKit `ithmb` table or embedded RAW JPEG).
                    let fastThumb = try await photoSource.loadThumbnail(
                        for: asset,
                        maxPixelSize: 360,
                        fastFormat: true,
                        allowNetworkAccess: false
                    )
                    guard !Task.isCancelled else { return }
                    let maxSide = max(fastThumb.width, fastThumb.height)
                    if maxSide >= 240 {
                        self.crispThumbnailAssetIDs.insert(asset.id)
                    }
                    self.stageThumbnailForPublish(fastThumb, for: asset.id)
                    if self.selectedAssetID == asset.id && self.activeFallbackImage == nil {
                        self.activeFallbackImage = fastThumb
                    }
                    if maxSide < 240 {
                        self.enqueueThumbnailCrispUpgrade(for: asset)
                    }
                } catch is CancellationError {
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    // Local fast table missed (e.g., iCloud-evicted photo): route to isolated 4-slot network lane
                    // so slow iCloud downloads never head-of-line block local RAW scrolling.
                    self.enqueueThumbnailCrispUpgrade(for: asset)
                }
            }
        }
    }

    private func enqueueThumbnailCrispUpgrade(for asset: PhotoAsset) {
        guard !crispThumbnailAssetIDs.contains(asset.id),
              thumbnailUpgradeTasks[asset.id] == nil else { return }
        if let existingIdx = pendingThumbnailUpgradeQueue.firstIndex(where: { $0.id == asset.id }) {
            pendingThumbnailUpgradeQueue.remove(at: existingIdx)
        } else if pendingThumbnailUpgradeQueue.count >= maxPendingThumbnailUpgrades {
            pendingThumbnailUpgradeQueue.removeFirst()
        }
        pendingThumbnailUpgradeQueue.append(asset)
        pumpThumbnailUpgradeQueue()
    }

    private func pumpThumbnailUpgradeQueue() {
        while thumbnailUpgradeTasks.count < maxConcurrentThumbnailUpgrades,
              !pendingThumbnailUpgradeQueue.isEmpty {
            let asset = pendingThumbnailUpgradeQueue.removeLast()
            guard !crispThumbnailAssetIDs.contains(asset.id),
                  thumbnailUpgradeTasks[asset.id] == nil else { continue }

            let photoSource = services.photoSource
            thumbnailUpgradeTasks[asset.id] = Task {
                defer {
                    self.thumbnailUpgradeTasks[asset.id] = nil
                    self.pumpThumbnailUpgradeQueue()
                }
                do {
                    let crisp = try await photoSource.loadThumbnail(
                        for: asset,
                        maxPixelSize: 360,
                        fastFormat: false,
                        allowNetworkAccess: true
                    )
                    guard !Task.isCancelled else { return }
                    self.crispThumbnailAssetIDs.insert(asset.id)
                    self.stageThumbnailForPublish(crisp, for: asset.id)
                    if self.selectedAssetID == asset.id && self.activeFallbackImage == nil {
                        self.activeFallbackImage = crisp
                    }
                } catch {
                    // Non-fatal in thumbnail lists.
                }
            }
        }
    }

    /// Coalesces concurrent thumbnail completions within a 10 ms frame window so 16 parallel tile loads
    /// trigger one SwiftUI `@Observable` `thumbnails` invalidation instead of 16 separate grid layouts.
    private func stageThumbnailForPublish(_ image: CGImage, for assetID: String) {
        if thumbnailFlushTask == nil && stagedCompletedThumbnails.isEmpty {
            // Publish first ready tile immediately (0 ms latency), then open a 10 ms coalescing window
            // for sibling tiles completing on the same display frame.
            storeThumbnail(image, for: assetID)
            thumbnailFlushTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(10))
                guard let self else { return }
                self.flushStagedThumbnails()
            }
            return
        }
        stagedCompletedThumbnails[assetID] = image
    }

    private func flushStagedThumbnails() {
        thumbnailFlushTask = nil
        guard !stagedCompletedThumbnails.isEmpty else { return }
        let batch = stagedCompletedThumbnails
        stagedCompletedThumbnails.removeAll(keepingCapacity: true)

        var nextThumbnails = thumbnails
        let batchKeys = Set(batch.keys)
        if !thumbnailLRUOrder.isEmpty {
            thumbnailLRUOrder.removeAll { batchKeys.contains($0) }
        }
        for (assetID, image) in batch {
            nextThumbnails[assetID] = image
            thumbnailLRUOrder.append(assetID)
        }
        while thumbnailLRUOrder.count > maxCachedThumbnails {
            let evicted = thumbnailLRUOrder.removeFirst()
            if evicted != selectedAssetID {
                nextThumbnails.removeValue(forKey: evicted)
                crispThumbnailAssetIDs.remove(evicted)
            }
        }
        thumbnails = nextThumbnails
    }

    private func storeThumbnail(_ image: CGImage, for assetID: String) {
        thumbnails[assetID] = image
        touchThumbnailLRU(assetID)
        while thumbnailLRUOrder.count > maxCachedThumbnails {
            let evicted = thumbnailLRUOrder.removeFirst()
            if evicted != selectedAssetID {
                thumbnails.removeValue(forKey: evicted)
                crispThumbnailAssetIDs.remove(evicted)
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

    private func applyDecodedMetadataIfChanged(
        updatedMetadata: EXIFMetadata?,
        resolvedFilename: String?,
        assetID: String
    ) -> CatalogBatchWrite? {
        guard let idx = assetIndexByID[assetID], assets.indices.contains(idx) else { return nil }
        let metaChanged = updatedMetadata != nil && assets[idx].metadata != updatedMetadata
        let nameChanged = resolvedFilename != nil && assets[idx].filename != resolvedFilename
        guard metaChanged || nameChanged else { return nil }

        let hasSearch = !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        var persistedOptical: PersistedOpticalEXIF?
        mutateAssetInPlace(id: assetID, invalidatesFilters: hasSearch) { target in
            if let updatedMeta = updatedMetadata {
                target.metadata = updatedMeta
                target.opticalMetadataIndexed = true
                persistedOptical = PersistedOpticalEXIF(from: updatedMeta)
            }
            if let resolvedName = resolvedFilename {
                target.filename = resolvedName
            }
        }
        guard let persistedOptical else { return nil }
        return CatalogBatchWrite(
            assetID: assetID,
            opticalEXIFUpdate: .set(persistedOptical)
        )
    }

    private func loadFullResolution(
        for assetID: String,
        fullSensorResolution: Bool,
        isRapidScrub: Bool = false
    ) {
        cancelDecodeTask()
        if fullSensorUpgradeAssetID != assetID {
            cancelFullSensorUpgradeTask()
        }
        guard let asset = asset(forID: assetID) else { return }

        let targetTier: FrameQualityTier = fullSensorResolution ? .fullSensor : .working4K
        if activeFrameAssetID == assetID,
           let current = activeFrame,
           current.tier >= targetTier {
            downloadProgress = nil
            return
        }

        if !isRapidScrub {
            services.imageRenderer.prioritizeInteractiveDecode(for: assetID)
        }

        let renderer = services.imageRenderer
        let photoSource = services.photoSource
        let decodeToken = UUID()

        activeDecodeToken = decodeToken
        decodeTaskAssetID = assetID
        decodeTaskIsFullSensor = fullSensorResolution
        decodeTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.activeDecodeToken == decodeToken {
                    self.activeDecodeToken = nil
                    self.decodeTaskAssetID = nil
                    self.decodeTaskIsFullSensor = false
                    self.decodeTask = nil
                }
            }
            do {
                // Stage 0 (< 0.4 ms): On scrub cache miss, upload any in-memory 320px thumbnail to GPU immediately
                // so MetalImageViewport renders without waiting for cold disk / PhotoKit scrub decode.
                if self.activeFrameAssetID != assetID,
                   let existingThumb = self.thumbnails[assetID] {
                    self.activeFallbackImage = existingThumb
                    if let previewFrame = try? await renderer.uploadPreview(existingThumb),
                       !Task.isCancelled,
                       self.activeDecodeToken == decodeToken,
                       self.selectedAssetID == assetID,
                       self.activeFrameAssetID != assetID {
                        self.activeFrame = previewFrame
                        self.activeFrameAssetID = assetID
                    }
                }

                // Stage 1 (< 20 ms): Display Tier 1.5 embedded-JPEG / preheated-PhotoKit scrub texture immediately.
                if self.activeDecodeToken == decodeToken,
                   (self.activeFrameAssetID != assetID || (self.activeFrame?.tier ?? .thumbnail) < .fastScrub) {
                    if let scrubFrame = try? await renderer.decodeScrubPreviewFrame(for: asset, maxPixelSize: 2560),
                       !Task.isCancelled,
                       self.activeDecodeToken == decodeToken,
                       self.selectedAssetID == assetID {
                        if self.activeFrameAssetID != assetID || (self.activeFrame?.tier ?? .thumbnail) < scrubFrame.tier {
                            self.activeFrame = scrubFrame
                            self.activeFrameAssetID = assetID
                        }
                    } else if !Task.isCancelled,
                              self.activeDecodeToken == decodeToken,
                              self.selectedAssetID == assetID,
                              self.activeFrameAssetID != assetID {
                        if let fastThumb = try? await photoSource.loadThumbnail(for: asset, maxPixelSize: 640, fastFormat: true),
                           !Task.isCancelled,
                           self.activeDecodeToken == decodeToken,
                           self.selectedAssetID == assetID {
                            self.activeFallbackImage = fastThumb
                            if self.activeFrameAssetID != assetID,
                               let previewFrame = try? await renderer.uploadPreview(fastThumb),
                               !Task.isCancelled,
                               self.activeDecodeToken == decodeToken,
                               self.selectedAssetID == assetID {
                                self.activeFrame = previewFrame
                                self.activeFrameAssetID = assetID
                            }
                        }
                    }
                }

                try Task.checkCancellation()

                // Settle gate: debounce heavy Tier-2 16-bit 4K CIRAWFilter demosaicing while arrow key is held down.
                if isRapidScrub {
                    try await Task.sleep(for: .milliseconds(120))
                    try Task.checkCancellation()
                }

                guard self.activeDecodeToken == decodeToken,
                      self.selectedAssetID == assetID else { return }
                if self.activeFrameAssetID == assetID,
                   let current = self.activeFrame,
                   current.tier >= targetTier {
                    self.downloadProgress = nil
                    return
                }

                // Stage 2: Full Tier 2 decode through decoupled `ImageRenderService`.
                let decoded = try await renderer.decodeFrame(for: asset, fullSensor: fullSensorResolution) { progress in
                    Task { @MainActor in
                        guard self.activeDecodeToken == decodeToken,
                              self.selectedAssetID == assetID else { return }
                        self.downloadProgress = progress < 0.99 ? progress : nil
                    }
                }

                try Task.checkCancellation()
                guard self.activeDecodeToken == decodeToken,
                      self.selectedAssetID == assetID else { return }

                let pendingOpticalWrite = self.applyDecodedMetadataIfChanged(
                    updatedMetadata: decoded.updatedMetadata,
                    resolvedFilename: decoded.resolvedFilename,
                    assetID: assetID
                )

                self.activeFrame = decoded.frame
                self.activeFrameAssetID = assetID
                self.downloadProgress = nil

                if let pendingOpticalWrite {
                    do {
                        let activeCatalog = try await self.resolveCatalog()
                        try await activeCatalog.saveStatesBatch([pendingOpticalWrite])
                    } catch is CancellationError {
                        return
                    } catch {
                        Self.logger.error("Failed persisting decoded EXIF metadata for \(assetID): \(error.localizedDescription)")
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                guard self.activeDecodeToken == decodeToken,
                      self.selectedAssetID == assetID else { return }
                if self.activeFrameAssetID != assetID {
                    self.activeFrame = nil
                }
                self.downloadProgress = nil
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

    private struct RefinementEpisode: Sendable {
        let initialAssetIDs: [String]
        let isMultiFrameCandidate: Bool
    }

    private struct RefinementChunk: Sendable {
        let episodes: [RefinementEpisode]
        let hasMultiFrameEpisode: Bool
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
        sceneTagIndexingTask?.cancel()
        opticalMetadataIndexingTask?.cancel()
        activeGroupScoringTask?.cancel()
        cancelWildlifeScan()

        let visibleLoaded: [PhotoAsset]
        if !stagedPhotoDeletions.isEmpty {
            let stagedIDs = Set(stagedPhotoDeletions.map(\.assetID))
            let activeAlbumID: String?
            if case let .photosAlbum(album) = activeSource {
                activeAlbumID = album.id
            } else {
                activeAlbumID = nil
            }
            var filtered: [PhotoAsset] = []
            filtered.reserveCapacity(loaded.count)
            for item in loaded {
                if stagedIDs.contains(item.id) {
                    stagedAssetSnapshotsByID[item.id] = item
                    if let activeAlbumID {
                        stagedAssetSourceAlbumIDByID[item.id] = activeAlbumID
                    }
                } else {
                    filtered.append(item)
                }
            }
            visibleLoaded = filtered
        } else {
            visibleLoaded = loaded
        }

        self.assets = visibleLoaded
        self.insightsDrilldownFilter = nil
        self.speciesFilterLabel = nil
        self.speciesFamilyFilterLabel = nil

        guard !visibleLoaded.isEmpty else {
            self.setGroupsAsSystemUpdate([])
            self.isIndexingOpticalMetadata = false
            self.opticalMetadataIndexedCount = 0
            self.opticalMetadataTotalCount = 0
            return
        }

        let manualLockedIDs = visibleLoaded.compactMap { item -> String? in
            guard let manualID = item.manualGroupID, !manualID.isEmpty else { return nil }
            return item.id
        }
        if !manualLockedIDs.isEmpty {
            self.userLockedGroupAssetIDs.formUnion(manualLockedIDs)
        }

        let grouper = services.grouper
        let gapSeconds = burstMaxGapSeconds

        // Stage 1 (<50-100 ms even on 25,000+ photos): Immediately paint baseline temporal groups.
        let baselineGroups = await grouper.classifyGroups(
            assets: visibleLoaded,
            maxBurstGapSeconds: gapSeconds,
            loadPreview: nil
        )
        guard self.sourceGeneration == generation, !Task.isCancelled else { return }
        let sanitizedBaseline = self.sanitizeGroupsAgainstLiveAssets(baselineGroups)
        self.setGroupsAsSystemUpdate(sanitizedBaseline)

        // Immediately begin 8-way concurrent header-only optical EXIF indexing for Apple Photos assets
        // lacking cached camera/lens/focal-length metadata (zero ANE/GPU usage, so it runs concurrently
        // even during wildlife scans and populates whole-gallery Insights & ⌘F search within seconds).
        self.startBackgroundOpticalMetadataIndexing(generation: generation)

        // For Smart Albums (Recents, RAW, Favorites), select the newest group at the bottom just like Apple Photos;
        // for shoot folders and user albums, start at the first group.
        let prefersNewestInitialSelection: Bool
        if case let .photosAlbum(album) = activeSource {
            prefersNewestInitialSelection = album.isSmartAlbum
        } else {
            prefersNewestInitialSelection = false
        }
        let initialGroup = prefersNewestInitialSelection ? sanitizedBaseline.last : sanitizedBaseline.first
        if let initialGroup {
            selectedGroupID = initialGroup.id
            if let initialAsset = initialGroup.primaryAssetID {
                selectAsset(id: initialAsset)
            }
        }

        // Stage 2 + 3: Stream Vision multi-signal refinement & burst ranking in newest-first local-only chunks
        // of up to 12 multi-frame episodes using ID-keyed per-episode surgical patching so live user edits
        // (Keep Only This, Delete, Split, Merge, Reclassify) are never overwritten and deleted frames never return.
        let episodeGap = max(12.0, gapSeconds)
        let slices = Self.buildEpisodeSlices(for: visibleLoaded, episodeGapSeconds: episodeGap)

        var chunks: [RefinementChunk] = []
        var currentEpisodes: [RefinementEpisode] = []
        var multiFrameCount = 0
        let maxMultiFrameEpisodesPerChunk = 12

        for slice in slices {
            let episode = RefinementEpisode(
                initialAssetIDs: visibleLoaded[slice.range].map(\.id),
                isMultiFrameCandidate: slice.isMultiFrameCandidate
            )
            currentEpisodes.append(episode)
            if episode.isMultiFrameCandidate {
                multiFrameCount += 1
            }
            if multiFrameCount >= maxMultiFrameEpisodesPerChunk {
                chunks.append(
                    RefinementChunk(
                        episodes: currentEpisodes,
                        hasMultiFrameEpisode: true
                    )
                )
                currentEpisodes.removeAll(keepingCapacity: true)
                multiFrameCount = 0
            }
        }
        if !currentEpisodes.isEmpty {
            chunks.append(
                RefinementChunk(
                    episodes: currentEpisodes,
                    hasMultiFrameEpisode: multiFrameCount > 0
                )
            )
        }

        let multiFrameChunkIndices = chunks.indices.filter { chunks[$0].hasMultiFrameEpisode }
        guard !multiFrameChunkIndices.isEmpty else {
            self.startBackgroundSceneTagIndexing(generation: generation)
            if self.autoIdentifyWildlifeOnOpen {
                self.scanUnscannedWildlife(automaticBackground: true)
            }
            return
        }

        // Order chunks newest-first, boosting whichever chunk contains the user's currently selected asset to #1.
        var executionOrder = Array(multiFrameChunkIndices.reversed())
        if let currentSelectedAssetID = selectedAssetID,
           let priorityPos = executionOrder.firstIndex(where: { chunkIdx in
               chunks[chunkIdx].episodes.contains { $0.initialAssetIDs.contains(currentSelectedAssetID) }
           }),
           priorityPos > 0 {
            let boosted = executionOrder.remove(at: priorityPos)
            executionOrder.insert(boosted, at: 0)
        }

        let photoSource = services.photoSource
        let activeCatalog: SidecarCatalog?
        do {
            activeCatalog = try await resolveCatalog()
        } catch is CancellationError {
            return
        } catch {
            Self.logger.error("Failed opening catalog for group refinement: \(error.localizedDescription)")
            activeCatalog = nil
        }
        guard self.sourceGeneration == generation, !Task.isCancelled else { return }

        groupRefinementTask = Task { [weak self] in
            guard let self else { return }

            var pendingBatches: [(episodes: [RefinementEpisode], refinedGroups: [PhotoGroup])] = []
            var lastPublishTime = CFAbsoluteTimeGetCurrent()

            for (orderPos, chunkIndex) in executionOrder.enumerated() {
                await self.yieldForMemoryBackpressureIfNeeded()
                while self.isScanningWildlife && self.activeWildlifeScanIsManual && !Task.isCancelled && self.sourceGeneration == generation {
                    try? await Task.sleep(for: .milliseconds(150))
                }
                guard self.sourceGeneration == generation, !Task.isCancelled else { return }
                let chunk = chunks[chunkIndex]

                let stagedIDs: Set<String> = self.stagedPhotoDeletions.isEmpty
                    ? []
                    : Set(self.stagedPhotoDeletions.map(\.assetID))
                var activeEpisodes: [RefinementEpisode] = []
                var builtChunkAssets: [PhotoAsset] = []

                for ep in chunk.episodes {
                    guard ep.isMultiFrameCandidate else { continue }
                    guard ep.initialAssetIDs.allSatisfy({ id in
                        !self.userLockedGroupAssetIDs.contains(id)
                            && (self.asset(forID: id)?.manualGroupID?.isEmpty ?? true)
                    }) else {
                        continue
                    }
                    let liveEpisodeAssets: [PhotoAsset] = ep.initialAssetIDs.compactMap { id in
                        guard !stagedIDs.contains(id) else { return nil }
                        return self.asset(forID: id)
                    }
                    guard liveEpisodeAssets.count > 1 else { continue }
                    activeEpisodes.append(ep)
                    builtChunkAssets.append(contentsOf: liveEpisodeAssets)
                }

                let chunkAssets = builtChunkAssets
                guard !chunkAssets.isEmpty else { continue }

                let chunkPreviewCache = OSAllocatedUnfairLock(initialState: [String: CGImage]())
                defer {
                    chunkPreviewCache.withLock { $0.removeAll(keepingCapacity: false) }
                }
                let loadChunkPreview: @Sendable (PhotoAsset) async throws -> CGImage = { [photoSource, chunkPreviewCache] item in
                    if let cached = chunkPreviewCache.withLock({ $0[item.id] }) {
                        return cached
                    }
                    let decoded = try await photoSource.loadThumbnail(
                        for: item,
                        maxPixelSize: 384,
                        fastFormat: true,
                        allowNetworkAccess: false
                    )
                    chunkPreviewCache.withLock { $0[item.id] = decoded }
                    return decoded
                }

                let refinedChunkGroups = await Task.detached(priority: .utility) { @Sendable [grouper, chunkAssets, gapSeconds, loadChunkPreview] in
                    return await grouper.classifyGroups(
                        assets: chunkAssets,
                        maxBurstGapSeconds: gapSeconds,
                        loadPreview: loadChunkPreview
                    )
                }.value

                while self.isScanningWildlife && self.activeWildlifeScanIsManual && !Task.isCancelled && self.sourceGeneration == generation {
                    try? await Task.sleep(for: .milliseconds(150))
                }
                guard self.sourceGeneration == generation, !Task.isCancelled else { return }

                // Rank only multi-frame bursts in this chunk that lack persisted sharpness scores.
                let unrankedBursts = refinedChunkGroups.filter { grp in
                    guard grp.kind == .burst, grp.assetIDs.count > 1 else { return false }
                    return grp.recommendedAssetID == nil
                }

                var finalChunkGroups = refinedChunkGroups
                var newChunkScores: [String: Double] = [:]

                if !unrankedBursts.isEmpty {
                    let rankedResult = await Task.detached(priority: .utility) { @Sendable [grouper, chunkAssets, unrankedBursts, loadChunkPreview] in
                        return await grouper.rankBursts(
                            assets: chunkAssets,
                            groups: unrankedBursts,
                            loadPreview: loadChunkPreview
                        )
                    }.value
                    chunkPreviewCache.withLock { $0.removeAll(keepingCapacity: false) }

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
                        let chunkAssetIDSet = Set(chunkAssets.map(\.id))
                        let writes: [CatalogBatchWrite] = newChunkScores.compactMap { assetID, score in
                            guard chunkAssetIDSet.contains(assetID) else { return nil }
                            return CatalogBatchWrite(
                                assetID: assetID,
                                sharpnessUpdate: .set(score)
                            )
                        }
                        if !writes.isEmpty {
                            Task.detached(priority: .background) { @Sendable [activeCatalog, writes] in
                                do {
                                    try await activeCatalog.saveStatesBatch(writes)
                                } catch is CancellationError {
                                    return
                                } catch {
                                    Self.logger.error("Failed persisting chunk burst sharpness scores: \(error.localizedDescription)")
                                }
                            }
                        }
                    }
                } else {
                    chunkPreviewCache.withLock { $0.removeAll(keepingCapacity: false) }
                }

                guard self.sourceGeneration == generation, !Task.isCancelled else { return }

                if !newChunkScores.isEmpty {
                    self.mutateAssetsInPlace(ids: Array(newChunkScores.keys), invalidatesFilters: false) { asset in
                        if let score = newChunkScores[asset.id] {
                            asset.sharpnessScore = score
                        }
                    }
                }

                pendingBatches.append((episodes: activeEpisodes, refinedGroups: finalChunkGroups))
                let now = CFAbsoluteTimeGetCurrent()
                if orderPos == 0 || (now - lastPublishTime) >= 0.30 {
                    self.applySurgicalRefinementPatch(pendingBatches)
                    pendingBatches.removeAll(keepingCapacity: true)
                    lastPublishTime = now
                }

                await Task.yield()
            }

            if !pendingBatches.isEmpty, self.sourceGeneration == generation, !Task.isCancelled {
                self.applySurgicalRefinementPatch(pendingBatches)
                pendingBatches.removeAll()
            }

            if self.sourceGeneration == generation, !Task.isCancelled {
                self.startBackgroundSceneTagIndexing(generation: generation)
                if self.autoIdentifyWildlifeOnOpen {
                    self.scanUnscannedWildlife(automaticBackground: true)
                }
            }
        }
    }

    /// Surgically splices Vision-refined episode groups into live `self.groups` in chronological order,
    /// discarding any episode locked or modified by the user while background refinement ran and
    /// preserving 100% of other live groups (culled singles, splits, merges, reclassifications).
    ///
    /// Args:
    ///   pendingBatches: Completed background refinement episodes and their refined `PhotoGroup` outputs.
    ///
    /// Note:
    ///   Follows Apple's Human Interface Guidelines (https://developer.apple.com/design/human-interface-guidelines)
    ///   for non-destructive background state reconciliation without disrupting user selection.
    private func applySurgicalRefinementPatch(
        _ pendingBatches: [(episodes: [RefinementEpisode], refinedGroups: [PhotoGroup])]
    ) {
        guard !pendingBatches.isEmpty else { return }

        let currentStagedIDs: Set<String> = stagedPhotoDeletions.isEmpty
            ? []
            : Set(stagedPhotoDeletions.map(\.assetID))

        var unlockedLiveAssetIDs = Set<String>()
        for batch in pendingBatches {
            for ep in batch.episodes {
                guard ep.initialAssetIDs.allSatisfy({ id in
                    !userLockedGroupAssetIDs.contains(id)
                        && (asset(forID: id)?.manualGroupID?.isEmpty ?? true)
                }) else {
                    continue
                }
                for id in ep.initialAssetIDs where assetIndexByID[id] != nil && !currentStagedIDs.contains(id) {
                    unlockedLiveAssetIDs.insert(id)
                }
            }
        }
        guard !unlockedLiveAssetIDs.isEmpty else { return }

        var candidateRefinedGroups: [PhotoGroup] = []
        for batch in pendingBatches {
            for grp in batch.refinedGroups {
                guard !grp.assetIDs.isEmpty,
                      grp.assetIDs.allSatisfy({ unlockedLiveAssetIDs.contains($0) }) else {
                    continue
                }
                candidateRefinedGroups.append(grp)
            }
        }

        var sanitizedRefined = sanitizeGroupsAgainstLiveAssets(candidateRefinedGroups)
        guard !sanitizedRefined.isEmpty else { return }

        var replacedAssetIDSet = Set<String>()
        for grp in sanitizedRefined {
            replacedAssetIDSet.formUnion(grp.assetIDs)
        }

        // Guard against any live group straddling replaced and non-replaced assets (e.g., concurrent merge).
        var conflictedAssetIDs = Set<String>()
        for live in groups {
            var hasReplaced = false
            var hasUnreplaced = false
            for id in live.assetIDs {
                if replacedAssetIDSet.contains(id) {
                    hasReplaced = true
                } else {
                    hasUnreplaced = true
                }
                if hasReplaced && hasUnreplaced {
                    conflictedAssetIDs.formUnion(live.assetIDs)
                    break
                }
            }
        }
        if !conflictedAssetIDs.isEmpty {
            sanitizedRefined.removeAll { grp in
                grp.assetIDs.contains { conflictedAssetIDs.contains($0) }
            }
            guard !sanitizedRefined.isEmpty else { return }
            replacedAssetIDSet.removeAll(keepingCapacity: true)
            for grp in sanitizedRefined {
                replacedAssetIDSet.formUnion(grp.assetIDs)
            }
        }

        func earliestAssetIndex(of grp: PhotoGroup) -> Int {
            var minIdx = Int.max
            for id in grp.assetIDs {
                if let idx = assetIndexByID[id], idx < minIdx {
                    minIdx = idx
                }
            }
            return minIdx
        }

        sanitizedRefined.sort { earliestAssetIndex(of: $0) < earliestAssetIndex(of: $1) }

        var survivingLiveGroups: [PhotoGroup] = []
        survivingLiveGroups.reserveCapacity(groups.count)
        var replacedOldGroups: [PhotoGroup] = []
        for live in groups {
            if live.assetIDs.contains(where: { replacedAssetIDSet.contains($0) }) {
                replacedOldGroups.append(live)
                continue
            }
            survivingLiveGroups.append(live)
        }

        var mergedGroups: [PhotoGroup] = []
        mergedGroups.reserveCapacity(survivingLiveGroups.count + sanitizedRefined.count)

        var liveIdx = 0
        var refinedIdx = 0
        while liveIdx < survivingLiveGroups.count && refinedIdx < sanitizedRefined.count {
            if earliestAssetIndex(of: sanitizedRefined[refinedIdx]) < earliestAssetIndex(of: survivingLiveGroups[liveIdx]) {
                mergedGroups.append(sanitizedRefined[refinedIdx])
                refinedIdx += 1
            } else {
                mergedGroups.append(survivingLiveGroups[liveIdx])
                liveIdx += 1
            }
        }
        if liveIdx < survivingLiveGroups.count {
            mergedGroups.append(contentsOf: survivingLiveGroups[liveIdx...])
        }
        if refinedIdx < sanitizedRefined.count {
            mergedGroups.append(contentsOf: sanitizedRefined[refinedIdx...])
        }

        let finalGroups = sanitizeGroupsAgainstLiveAssets(mergedGroups)

        let currentAssetID = selectedAssetID
        let previousGroupID = selectedGroupID
        let oldSelectedGroupPrimaryAssetByGroupID: [String: String] = Dictionary(
            uniqueKeysWithValues: selectedGroupIDs.compactMap { gid in
                guard let primary = group(forID: gid)?.primaryAssetID else { return nil }
                return (gid, primary)
            }
        )

        setGroupsAsSystemUpdate(finalGroups)

        // Re-key any in-memory Focus Stack / Panorama merge results or persisted records whose
        // originating group ID changed during refinement, using sourceAssetIDs overlap.
        let workflow = ContextualWorkflowController.shared(for: self)
        for oldGroup in replacedOldGroups where groupIndexByID[oldGroup.id] == nil {
            let hasMergeState = focusStackResults[oldGroup.id] != nil
                || panoramaResults[oldGroup.id] != nil
                || linkedMergedMastersByGroupID[oldGroup.id] != nil
                || savedMasterIdentifierByGroupID[oldGroup.id] != nil
                || unsavedMergedGroupIDs.contains(oldGroup.id)
                || excludedFocusSliceIDs[oldGroup.id] != nil
                || workflow.hiddenMergedGroupIDs.contains(oldGroup.id)
            guard hasMergeState else { continue }

            let candidateAssetIDs = linkedMergedMastersByGroupID[oldGroup.id]?.sourceAssetIDs ?? oldGroup.assetIDs
            var overlapCounts: [String: Int] = [:]
            for assetID in candidateAssetIDs {
                if let ownerID = owningGroupIDByAssetID[assetID] {
                    overlapCounts[ownerID, default: 0] += 1
                }
            }
            if overlapCounts.isEmpty {
                for assetID in oldGroup.assetIDs {
                    if let ownerID = owningGroupIDByAssetID[assetID] {
                        overlapCounts[ownerID, default: 0] += 1
                    }
                }
            }
            if let bestNewGroupID = overlapCounts.max(by: { $0.value < $1.value })?.key,
               bestNewGroupID != oldGroup.id {
                rekeyMergedMasterState(from: oldGroup.id, to: bestNewGroupID)
            }
        }

        isUpdatingMultiSelectionInternally = true
        defer { isUpdatingMultiSelectionInternally = false }

        if let currentAssetID,
           let ownerGroupID = owningGroupIDByAssetID[currentAssetID] {
            selectedGroupID = ownerGroupID
            if let previousGroupID, previousGroupID != ownerGroupID,
               selectedGroupIDs.contains(previousGroupID) {
                selectedGroupIDs.remove(previousGroupID)
                selectedGroupIDs.insert(ownerGroupID)
            }
            if groupSelectionAnchorID == previousGroupID {
                groupSelectionAnchorID = ownerGroupID
            }
        }

        for (oldGID, primaryAssetID) in oldSelectedGroupPrimaryAssetByGroupID
        where groupIndexByID[oldGID] == nil {
            selectedGroupIDs.remove(oldGID)
            if let remappedGID = owningGroupIDByAssetID[primaryAssetID] {
                selectedGroupIDs.insert(remappedGID)
                if groupSelectionAnchorID == oldGID {
                    groupSelectionAnchorID = remappedGID
                }
            } else if groupSelectionAnchorID == oldGID {
                groupSelectionAnchorID = selectedGroupID
            }
        }
    }

    /// Indexes coarse biological & scene tags (`"bird"`, `"plant"`, `"flower"`, `"mountain"`, etc.)
    /// in the background using fast local `384px` thumbnails (`allowNetworkAccess: false`, `~2 ms/group` on ANE)
    /// and persists them to `SidecarCatalog` so `⌘F` search works immediately across the library.
    private func startBackgroundSceneTagIndexing(generation: UInt64) {
        sceneTagIndexingTask?.cancel()
        let snapshotGroups = Array(groups.reversed())
        guard !snapshotGroups.isEmpty else { return }

        let photoSource = services.photoSource
        let speciesService = services.speciesID

        sceneTagIndexingTask = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            let activeCatalog = try? await self.resolveCatalog()
            var pendingUpdates: [(memberIDs: [String], tags: [String])] = []
            var lastFlushTime = CFAbsoluteTimeGetCurrent()

            for grp in snapshotGroups {
                while self.isScanningWildlife && self.activeWildlifeScanIsManual && !Task.isCancelled && self.sourceGeneration == generation {
                    try? await Task.sleep(for: .milliseconds(150))
                }
                guard self.sourceGeneration == generation, !Task.isCancelled else { return }
                guard let currentGroup = self.group(forID: grp.id),
                      let keyID = currentGroup.primaryAssetID ?? currentGroup.assetIDs.first,
                      let keyAsset = self.asset(forID: keyID),
                      !keyAsset.sceneTagsIndexed else {
                    continue
                }

                let thumb: CGImage
                do {
                    thumb = try await photoSource.loadThumbnail(
                        for: keyAsset,
                        maxPixelSize: 384,
                        fastFormat: true,
                        allowNetworkAccess: false
                    )
                } catch is CancellationError {
                    if Task.isCancelled || self.sourceGeneration != generation {
                        return
                    }
                    continue
                } catch {
                    continue
                }

                guard self.sourceGeneration == generation, !Task.isCancelled else { return }
                let tags = await speciesService.extractCoarseSceneTags(from: thumb)
                guard self.sourceGeneration == generation, !Task.isCancelled else { return }
                guard let liveGroup = self.group(forID: grp.id),
                      liveGroup.assetIDs.contains(keyAsset.id) else {
                    continue
                }

                pendingUpdates.append((liveGroup.assetIDs, tags))
                let now = CFAbsoluteTimeGetCurrent()
                if pendingUpdates.count >= 64 || (now - lastFlushTime) >= 0.35 {
                    let batch = pendingUpdates
                    pendingUpdates.removeAll(keepingCapacity: true)
                    lastFlushTime = now
                    await self.applyAndPersistSceneTagBatch(
                        batch,
                        generation: generation,
                        catalog: activeCatalog
                    )
                    await self.yieldForMemoryBackpressureIfNeeded()
                    await Task.yield()
                }
            }

            if !pendingUpdates.isEmpty {
                await self.applyAndPersistSceneTagBatch(
                    pendingUpdates,
                    generation: generation,
                    catalog: activeCatalog
                )
            }
        }
    }

    /// Streams header-only optical & exposure EXIF metadata (`cameraMake`, `cameraModel`, `lensModel`,
    /// `focalLengthMM`, `apertureFNumber`, `shutterSpeedSeconds`, `iso`) across all un-indexed Apple Photos
    /// assets using 8-way concurrent non-network header reads and persists them in `SidecarCatalog`.
    ///
    /// Runs in two progressive passes newest-first:
    /// 1. **Pass 1 (Group Keyframes):** Enriches one primary keyframe per group first and provisionally copies
    ///    camera/lens/focal-length to un-indexed sibling frames in the same burst so whole-gallery `Insights`
    ///    charts (`Focal Length Reach`, `Camera & Lens`) reflect 100% of the gallery within seconds.
    /// 2. **Pass 2 (Burst Siblings):** Refines exact per-frame focal length and exposure on remaining burst
    ///    members and persists every asset's optical EXIF to SQLite WAL so future launches take `< 5 ms`.
    private func startBackgroundOpticalMetadataIndexing(generation: UInt64) {
        opticalMetadataIndexingTask?.cancel()

        let lookup = assetsByIDSnapshot
        var keyframeTargets: [(asset: PhotoAsset, siblingIDs: [String])] = []
        var keyframeIDSet = Set<String>()

        for grp in groups.reversed() {
            guard let keyID = grp.primaryAssetID ?? grp.assetIDs.first,
                  let keyAsset = lookup[keyID] else { continue }
            let unindexedSiblings = grp.assetIDs.filter { id in
                id != keyID && lookup[id]?.opticalMetadataIndexed == false
            }
            if !keyAsset.opticalMetadataIndexed {
                keyframeTargets.append((keyAsset, unindexedSiblings))
                keyframeIDSet.insert(keyID)
            }
        }

        var siblingTargets: [PhotoAsset] = []
        for asset in assets.reversed() where !asset.opticalMetadataIndexed && !keyframeIDSet.contains(asset.id) {
            siblingTargets.append(asset)
        }

        let totalUnindexed = keyframeTargets.count + siblingTargets.count
        guard totalUnindexed > 0 else {
            isIndexingOpticalMetadata = false
            opticalMetadataIndexedCount = assets.count
            opticalMetadataTotalCount = assets.count
            return
        }

        let alreadyIndexedCount = max(0, assets.count - totalUnindexed)
        isIndexingOpticalMetadata = true
        opticalMetadataTotalCount = assets.count
        opticalMetadataIndexedCount = alreadyIndexedCount

        let photoSource = services.photoSource

        opticalMetadataIndexingTask = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            defer {
                if self.sourceGeneration == generation {
                    self.isIndexingOpticalMetadata = false
                }
            }

            let activeCatalog = try? await self.resolveCatalog()
            let maxConcurrency = 8

            struct OpticalResult: Sendable {
                let assetID: String
                let siblingIDs: [String]
                let metadata: EXIFMetadata?
            }

            var completedNew = 0
            var pendingResults: [OpticalResult] = []
            pendingResults.reserveCapacity(48)
            var lastFlushTime = CFAbsoluteTimeGetCurrent()

            @MainActor
            func flushOpticalBatch() async {
                guard !pendingResults.isEmpty else { return }
                let batch = pendingResults
                pendingResults.removeAll(keepingCapacity: true)
                lastFlushTime = CFAbsoluteTimeGetCurrent()

                guard self.sourceGeneration == generation, !Task.isCancelled else { return }

                var exactByID: [String: PersistedOpticalEXIF] = [:]
                var provisionalByID: [String: PersistedOpticalEXIF] = [:]
                var targetIDs: [String] = []
                var seenIDs = Set<String>()

                for item in batch {
                    guard let meta = item.metadata else { continue }
                    let optical = PersistedOpticalEXIF(from: meta)
                    exactByID[item.assetID] = optical
                    if seenIDs.insert(item.assetID).inserted {
                        targetIDs.append(item.assetID)
                    }
                    if optical.hasAnyOpticalField {
                        for sibID in item.siblingIDs where exactByID[sibID] == nil {
                            provisionalByID[sibID] = optical
                            if seenIDs.insert(sibID).inserted {
                                targetIDs.append(sibID)
                            }
                        }
                    }
                }

                self.opticalMetadataIndexedCount = min(
                    self.opticalMetadataTotalCount,
                    alreadyIndexedCount + completedNew
                )
                guard !targetIDs.isEmpty else { return }

                var catalogWrites: [CatalogBatchWrite] = []
                catalogWrites.reserveCapacity(exactByID.count)
                let hasActiveSearch = !self.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

                self.mutateAssetsInPlace(ids: targetIDs, invalidatesFilters: hasActiveSearch) { asset in
                    if let exact = exactByID[asset.id] {
                        asset.metadata = exact.merged(into: asset.metadata)
                        asset.opticalMetadataIndexed = true
                        catalogWrites.append(
                            CatalogBatchWrite(
                                assetID: asset.id,
                                opticalEXIFUpdate: .set(exact)
                            )
                        )
                    } else if !asset.opticalMetadataIndexed, let provisional = provisionalByID[asset.id] {
                        // Provisional burst-sibling enrichment updates Insights immediately while leaving
                        // `opticalMetadataIndexed = false` so Pass 2 records exact per-frame zoom/exposure to SQLite.
                        asset.metadata = provisional.merged(into: asset.metadata)
                    }
                }

                if let activeCatalog, !catalogWrites.isEmpty, !Task.isCancelled {
                    do {
                        try await activeCatalog.saveStatesBatch(catalogWrites)
                    } catch is CancellationError {
                        return
                    } catch {
                        Self.logger.error("Failed persisting optical EXIF batch: \(error.localizedDescription)")
                    }
                }
            }

            // Pass 1: Group keyframes (8-way concurrent) + instant burst-sibling optical propagation.
            await withTaskGroup(of: OpticalResult.self) { group in
                var nextIdx = 0
                while nextIdx < min(maxConcurrency, keyframeTargets.count) {
                    let entry = keyframeTargets[nextIdx]
                    nextIdx += 1
                    group.addTask {
                        let meta = await photoSource.loadOpticalMetadata(for: entry.asset)
                        return OpticalResult(assetID: entry.asset.id, siblingIDs: entry.siblingIDs, metadata: meta)
                    }
                }

                while let res = await group.next() {
                    if Task.isCancelled || self.sourceGeneration != generation {
                        group.cancelAll()
                        return
                    }
                    completedNew += 1
                    pendingResults.append(res)

                    if nextIdx < keyframeTargets.count {
                        let entry = keyframeTargets[nextIdx]
                        nextIdx += 1
                        group.addTask {
                            let meta = await photoSource.loadOpticalMetadata(for: entry.asset)
                            return OpticalResult(assetID: entry.asset.id, siblingIDs: entry.siblingIDs, metadata: meta)
                        }
                    }

                    let now = CFAbsoluteTimeGetCurrent()
                    if pendingResults.count >= 32 || (now - lastFlushTime) >= 0.25 {
                        await flushOpticalBatch()
                        await self.yieldForMemoryBackpressureIfNeeded()
                        await Task.yield()
                    }
                }
            }
            await flushOpticalBatch()

            guard !Task.isCancelled, self.sourceGeneration == generation, !siblingTargets.isEmpty else {
                return
            }

            // Pass 2: Exact per-frame optical EXIF & SQLite persistence for remaining multi-frame burst siblings.
            await withTaskGroup(of: OpticalResult.self) { group in
                var nextIdx = 0
                while nextIdx < min(maxConcurrency, siblingTargets.count) {
                    let sibling = siblingTargets[nextIdx]
                    nextIdx += 1
                    group.addTask {
                        let meta = await photoSource.loadOpticalMetadata(for: sibling)
                        return OpticalResult(assetID: sibling.id, siblingIDs: [], metadata: meta)
                    }
                }

                while let res = await group.next() {
                    if Task.isCancelled || self.sourceGeneration != generation {
                        group.cancelAll()
                        return
                    }
                    completedNew += 1
                    pendingResults.append(res)

                    if nextIdx < siblingTargets.count {
                        let sibling = siblingTargets[nextIdx]
                        nextIdx += 1
                        group.addTask {
                            let meta = await photoSource.loadOpticalMetadata(for: sibling)
                            return OpticalResult(assetID: sibling.id, siblingIDs: [], metadata: meta)
                        }
                    }

                    let now = CFAbsoluteTimeGetCurrent()
                    if pendingResults.count >= 48 || (now - lastFlushTime) >= 0.30 {
                        await flushOpticalBatch()
                        await self.yieldForMemoryBackpressureIfNeeded()
                        await Task.yield()
                    }
                }
            }
            await flushOpticalBatch()
        }
    }

    private func applyAndPersistSceneTagBatch(
        _ batch: [(memberIDs: [String], tags: [String])],
        generation: UInt64,
        catalog activeCatalog: SidecarCatalog?
    ) async {
        guard !batch.isEmpty, sourceGeneration == generation, !Task.isCancelled else { return }

        var tagsByID: [String: [String]] = [:]
        var targetIDs: [String] = []
        for entry in batch {
            for memberID in entry.memberIDs where tagsByID[memberID] == nil {
                tagsByID[memberID] = entry.tags
                targetIDs.append(memberID)
            }
        }
        guard !targetIDs.isEmpty else { return }

        var catalogWrites: [CatalogBatchWrite] = []
        catalogWrites.reserveCapacity(targetIDs.count)
        let hasActiveSearch = !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        mutateAssetsInPlace(ids: targetIDs, invalidatesFilters: hasActiveSearch) { asset in
            guard let tags = tagsByID[asset.id] else { return }
            if !asset.sceneTagsIndexed || asset.sceneTags != tags {
                asset.sceneTags = tags
                asset.sceneTagsIndexed = true
                catalogWrites.append(
                    CatalogBatchWrite(
                        assetID: asset.id,
                        sceneTagsUpdate: CatalogBatchWrite.makeSceneTagsUpdate(tags)
                    )
                )
            }
        }

        if let activeCatalog, !catalogWrites.isEmpty, !Task.isCancelled {
            do {
                try await activeCatalog.saveStatesBatch(catalogWrites)
            } catch is CancellationError {
                return
            } catch {
                Self.logger.error("Failed persisting scene tags batch: \(error.localizedDescription)")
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
            self.mutateAssetsInPlace(ids: Array(ranked.scores.keys), invalidatesFilters: false) { asset in
                if let score = ranked.scores[asset.id] {
                    asset.sharpnessScore = score
                }
            }
            if let recommended = ranked.groups.first?.recommendedAssetID,
               let gIdx = self.groupIndexByID[targetGroupID],
               self.groups.indices.contains(gIdx),
               self.groups[gIdx].assetIDs.count > 1,
               self.groups[gIdx].assetIDs.contains(recommended) {
                self.isSystemGroupUpdate = true
                self.groups[gIdx].recommendedAssetID = recommended
                self.isSystemGroupUpdate = false
            }

            if !ranked.scores.isEmpty {
                let memberAssetIDSet = Set(memberAssets.map(\.id))
                let writes: [CatalogBatchWrite] = ranked.scores.compactMap { assetID, score in
                    guard memberAssetIDSet.contains(assetID) else { return nil }
                    return CatalogBatchWrite(
                        assetID: assetID,
                        sharpnessUpdate: .set(score)
                    )
                }
                if !writes.isEmpty {
                    do {
                        let activeCatalog = try await self.resolveCatalog()
                        try await activeCatalog.saveStatesBatch(writes)
                    } catch is CancellationError {
                        return
                    } catch {
                        Self.logger.error("Failed persisting burst sharpness scores for \(targetGroupID): \(error.localizedDescription)")
                    }
                }
            }
        }
    }

    private func mergeCatalogState(into loaded: [PhotoAsset]) async -> [PhotoAsset] {
        guard !loaded.isEmpty else { return loaded }
        let activeCatalog: SidecarCatalog?
        if let catalog {
            activeCatalog = catalog
        } else {
            do {
                activeCatalog = try await resolveCatalog()
            } catch {
                Self.logger.error("Failed opening catalog while merging state: \(error.localizedDescription)")
                activeCatalog = nil
            }
        }
        guard let activeCatalog else { return loaded }
        do {
            let saved = try await activeCatalog.loadStates(for: loaded.map(\.id))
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
                    if !state.sceneTags.isEmpty {
                        copy.sceneTags = state.sceneTags
                    }
                    if state.sceneTagsIndexed {
                        copy.sceneTagsIndexed = state.sceneTagsIndexed
                    }
                    if let bbox = state.subjectBoundingBox {
                        copy.subjectBoundingBox = bbox
                    }
                    if let optical = state.opticalEXIF {
                        copy.metadata = optical.merged(into: copy.metadata)
                    }
                    if state.opticalMetadataIndexed {
                        copy.opticalMetadataIndexed = true
                    }
                    if let groupOverride = state.groupKindOverride {
                        copy.groupKindOverride = groupOverride
                    }
                    if let manualGroupID = state.manualGroupID, !manualGroupID.isEmpty {
                        copy.manualGroupID = manualGroupID
                    }
                }
                return copy
            }
        } catch {
            Self.logger.error("Failed to read catalog states: \(error.localizedDescription)")
            self.presentPersistenceError("Could not load saved metadata from catalog: \(error.localizedDescription)")
            return loaded
        }
    }

    /// Cancels all active background indexing, refinement, decode, wildlife scan, and local key-monitor tasks.
    public func cancelAllBackgroundTasks() {
        stopMemoryWatchdog()
        sourceGeneration &+= 1
        speciesWarmupTask?.cancel()
        speciesWarmupTask = nil
        sourceLoadTask?.cancel()
        sourceLoadTask = nil
        groupRefinementTask?.cancel()
        groupRefinementTask = nil
        sceneTagIndexingTask?.cancel()
        sceneTagIndexingTask = nil
        opticalMetadataIndexingTask?.cancel()
        opticalMetadataIndexingTask = nil
        isIndexingOpticalMetadata = false
        activeGroupScoringTask?.cancel()
        activeGroupScoringTask = nil
        subjectBoxDetectionTask?.cancel()
        subjectBoxDetectionTask = nil
        activeSubjectBoxTaskID = nil
        isDetectingSubjectBox = false
        cancelDecodeTask()
        cancelFullSensorUpgradeTask()
        inFlightPyramidAssetIDs.removeAll()
        hudDismissTask?.cancel()
        hudDismissTask = nil
        mergeBannerDismissTask?.cancel()
        mergeBannerDismissTask = nil
        completedMergeBanner = nil
        showBackgroundMergesPopover = false
        showStagedTrashPopover = false
        cancelWildlifeScan()
        ContextualWorkflowController.shared(for: self).cancelAllOperations(state: self)
        InspectorSpeciesController.shared(for: self).cancelActiveTasks()
        LoupeCompareController.shared(for: self).teardown()
        thumbnailTasks.values.forEach { $0.cancel() }
        thumbnailTasks.removeAll()
        thumbnailUpgradeTasks.values.forEach { $0.cancel() }
        thumbnailUpgradeTasks.removeAll()
        thumbnailFlushTask?.cancel()
        thumbnailFlushTask = nil
        stagedCompletedThumbnails.removeAll()
        pendingThumbnailQueue.removeAll()
        pendingThumbnailUpgradeQueue.removeAll()
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
    }

    private func clearCurrentImages() {
        speciesWarmupTask?.cancel()
        speciesWarmupTask = nil
        groupRefinementTask?.cancel()
        groupRefinementTask = nil
        sceneTagIndexingTask?.cancel()
        sceneTagIndexingTask = nil
        opticalMetadataIndexingTask?.cancel()
        opticalMetadataIndexingTask = nil
        isIndexingOpticalMetadata = false
        opticalMetadataIndexedCount = 0
        opticalMetadataTotalCount = 0
        activeGroupScoringTask?.cancel()
        activeGroupScoringTask = nil
        cancelWildlifeScan()
        wildlifeScanSightingsFoundCount = 0
        subjectBoxDetectionTask?.cancel()
        subjectBoxDetectionTask = nil
        activeSubjectBoxTaskID = nil
        isSubjectHighlightActive = false
        activeSubjectBoundingBox = nil
        isDetectingSubjectBox = false
        refinedSubjectBoxAssetIDs.removeAll()
        cancelDecodeTask()
        cancelFullSensorUpgradeTask()
        inFlightPyramidAssetIDs.removeAll()
        // Allow in-flight background Focus Stack / Panorama merges (e.g., 120-slice stacks) to continue
        // across Apple Photos sub-album switches; only `cancelAllBackgroundTasks()` aborts them on teardown.
        let workflow = ContextualWorkflowController.shared(for: self)
        let hasInFlightMerges = workflow.isMergingFocusStack
            || workflow.isStitchingPanorama
            || !workflow.savingMasterGroupIDs.isEmpty
            || !unsavedMergedGroupIDs.isEmpty
        InspectorSpeciesController.shared(for: self).cancelActiveTasks()
        LoupeCompareController.shared(for: self).teardown()
        thumbnailTasks.values.forEach { $0.cancel() }
        thumbnailTasks.removeAll()
        thumbnailUpgradeTasks.values.forEach { $0.cancel() }
        thumbnailUpgradeTasks.removeAll()
        thumbnailFlushTask?.cancel()
        thumbnailFlushTask = nil
        stagedCompletedThumbnails.removeAll()
        crispThumbnailAssetIDs.removeAll()
        pendingThumbnailQueue.removeAll()
        pendingThumbnailUpgradeQueue.removeAll()
        thumbnails.removeAll()
        thumbnailLRUOrder.removeAll()
        lastGalleryAppearedIndex = 0
        lastGalleryPrefetchAnchorIndex = -100
        services.photoSource.clearSourceCaches()
        services.imageRenderer.clearCaches()
        clearMergedArtifactImageCache()
        tilePyramidManifestCache.removeAll()
        tilePyramidManifestLRU.removeAll()
        deletionSessionEpoch &+= 1
        undoManager.removeAllActions()
        cachedDiscoveredSpeciesLabels = nil
        cachedDiscoveredFamilyLabels = nil
        assets = []
        userLockedGroupAssetIDs.removeAll()
        setGroupsAsSystemUpdate([])
        if !hasInFlightMerges {
            mergedMasterLRUOrder.removeAll()
            focusStackResults.removeAll()
            panoramaResults.removeAll()
            unsavedMergedGroupIDs.removeAll()
            savedMasterIdentifierByGroupID.removeAll()
        }
        speciesPredictionLRUOrder.removeAll()
        excludedFocusSliceIDs.removeAll()
        speciesPredictions.removeAll()
        insightsDrilldownFilter = nil
        speciesFilterLabel = nil
        speciesFamilyFilterLabel = nil
        activeFrame = nil
        activeFrameAssetID = nil
        activeFallbackImage = nil
        downloadProgress = nil
        isCompareModeActive = false
        compareCandidateAssetID = nil
        selectedGroupID = nil
        selectedAssetID = nil
        selectedGroupIDs.removeAll()
        groupSelectionAnchorID = nil
        selectedAssetIDs.removeAll()
        assetSelectionAnchorID = nil
    }
}
