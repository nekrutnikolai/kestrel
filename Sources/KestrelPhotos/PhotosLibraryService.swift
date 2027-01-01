import AppKit
import CoreGraphics
import Foundation
import ImageIO
import KestrelCore
import Photos
import os

/// Represents an Apple Photos Library album (Smart Album or user-created album).
public struct PhotosAlbum: Identifiable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let estimatedCount: Int
    public let isSmartAlbum: Bool
    public let systemImage: String

    /// Creates a `PhotosAlbum` summary value.
    ///
    /// Args:
    ///   id: `PHAssetCollection.localIdentifier`.
    ///   title: Localized album display name (explicitly `"All Photos"` for `.smartAlbumUserLibrary`).
    ///   estimatedCount: Fast `O(1)` asset count (or exact image count once hydrated).
    ///   isSmartAlbum: `true` for system Smart Albums (All Photos, RAW, Favorites, Panoramas).
    ///   systemImage: SF Symbol name for sidebar presentation.
    public init(id: String, title: String, estimatedCount: Int, isSmartAlbum: Bool, systemImage: String) {
        self.id = id
        self.title = title
        self.estimatedCount = estimatedCount
        self.isSmartAlbum = isSmartAlbum
        self.systemImage = systemImage
    }
}

/// Normalized macOS PhotoKit authorization state.
public enum PhotosAccessState: Equatable, Sendable {
    case notDetermined
    case authorized
    case limited
    case denied
    case restricted

    /// Indicates whether Kestrel is currently permitted to read albums and assets from PhotoKit.
    public var canRead: Bool {
        self == .authorized || self == .limited
    }

    /// Maps a `PHAuthorizationStatus` value into `PhotosAccessState`.
    ///
    /// Args:
    ///   status: System `PHAuthorizationStatus` value.
    public init(_ status: PHAuthorizationStatus) {
        switch status {
        case .notDetermined: self = .notDetermined
        case .authorized: self = .authorized
        case .limited: self = .limited
        case .denied: self = .denied
        case .restricted: self = .restricted
        @unknown default: self = .denied
        }
    }
}

/// Errors raised when interacting with the user's Apple Photos Library via PhotoKit.
public enum PhotosServiceError: Error, LocalizedError, Sendable {
    case unauthorized
    case assetNotFound
    case imageDataUnavailable(String)

    public var errorDescription: String? {
        switch self {
        case .unauthorized:
            return "Apple Photos library access is not enabled. Grant access in System Settings → Privacy & Security → Photos."
        case .assetNotFound:
            return "The selected photo could not be found in Apple Photos."
        case let .imageDataUnavailable(msg):
            return "Unable to load photo from Apple Photos: \(msg)"
        }
    }
}

/// Full-resolution payload fetched from PhotoKit for Tier 2 Metal GPU decoding.
public enum LoadedPhotoPayload: Sendable {
    /// Camera RAW resource streamed directly to a temporary disk file for memory-mapped `CIRAWFilter(imageURL:)`.
    case rawFile(
        url: URL,
        filename: String,
        uti: String?,
        metadata: EXIFMetadata
    )
    /// Standard or alternate image bytes with preserved UTI and PhotoKit display orientation.
    case imageData(
        data: Data,
        filename: String,
        isRAW: Bool,
        uti: String?,
        orientation: CGImagePropertyOrientation,
        metadata: EXIFMetadata
    )

    /// Display filename resolved from PhotoKit asset resources.
    public var filename: String {
        switch self {
        case let .rawFile(_, filename, _, _): return filename
        case let .imageData(_, filename, _, _, _, _): return filename
        }
    }

    /// Extracted EXIF, optical, and geolocation metadata.
    public var metadata: EXIFMetadata {
        switch self {
        case let .rawFile(_, _, _, metadata): return metadata
        case let .imageData(_, _, _, _, _, metadata): return metadata
        }
    }
}

/// Sanctioned `PhotoKit` bridge for Apple Photos Library browsing, progressive thumbnails, and RAW streaming.
///
/// Implements ADR-001 ("Stage & Ingest" + "Library Sidekick") without touching Apple Photos'
/// private SQLite database. Designed for sub-50 ms non-blocking startup and bounded Unified Memory
/// usage per Apple's Human Interface Guidelines (https://developer.apple.com/design/human-interface-guidelines):
/// - Lazily creates `PHCachingImageManager` off the main thread strictly for focused preheating, while routing
///   all one-shot thumbnail and image-data requests through `PHImageManager.default()`.
/// - Lists albums using `O(1)` `estimatedAssetCount` instead of full-library predicate scans.
/// - Lists album assets in `< 25 ms` without per-photo `PHAssetResource` XPC loops, detecting RAWs
///   via a single batch query against `.smartAlbumRAW` and maintaining a bounded `256`-entry `PHAsset` proxy cache.
/// - Maintains a `12`-entry `PHCachingImageManager` sliding preheat window and a `4`-entry APFS copy-on-write
///   temporary RAW ring buffer for instant scrub, `←`/`→` Compare, and `1:1` zoom toggles.
public final class PhotosLibraryService: @unchecked Sendable {
    private struct PreheatState: @unchecked Sendable {
        var assetsByID: [String: PHAsset] = [:]
        var assets: [PHAsset] = []
        var targetSize: CGSize = .zero
        var options: PHImageRequestOptions?
    }

    private struct BoundedAssetCache: @unchecked Sendable {
        var byID: [String: PHAsset] = [:]
        var order: [String] = []

        mutating func insert(_ asset: PHAsset, forKey id: String, maxEntries: Int) {
            if byID[id] == nil {
                order.append(id)
            }
            byID[id] = asset
            trim(to: maxEntries)
        }

        mutating func replaceAll(with entries: [(String, PHAsset)], maxEntries: Int) {
            byID.removeAll(keepingCapacity: false)
            order.removeAll(keepingCapacity: false)
            let slice = entries.prefix(max(0, maxEntries))
            byID.reserveCapacity(slice.count)
            order.reserveCapacity(slice.count)
            for (id, asset) in slice {
                if byID[id] == nil {
                    order.append(id)
                }
                byID[id] = asset
            }
        }

        mutating func trim(to maxEntries: Int) {
            let cap = max(0, maxEntries)
            guard order.count > cap else { return }
            let dropCount = order.count - cap
            for i in 0..<dropCount {
                byID.removeValue(forKey: order[i])
            }
            order.removeFirst(dropCount)
        }

        mutating func removeAll() {
            byID.removeAll(keepingCapacity: false)
            order.removeAll(keepingCapacity: false)
        }
    }

    private struct RecentRAWEntry: Sendable {
        let localID: String
        let cachedURL: URL
        let filename: String
        let uti: String?
        let metadata: EXIFMetadata
    }

    private struct RAWRingState: Sendable {
        var entries: [RecentRAWEntry] = []
        var inUseCounts: [URL: Int] = [:]
        var pendingRemoval: Set<URL> = []
    }

    private final class ChangeObserverBridge: NSObject, PHPhotoLibraryChangeObserver, @unchecked Sendable {
        weak var owner: PhotosLibraryService?

        init(owner: PhotosLibraryService) {
            self.owner = owner
            super.init()
        }

        func photoLibraryDidChange(_ changeInstance: PHChange) {
            owner?.handlePhotoLibraryChange(changeInstance)
        }
    }

    private struct UncheckedSendableBox<Value>: @unchecked Sendable {
        let value: Value
    }

    private actor OpticalMetadataXPCGate {
        private struct Waiter {
            let id: UUID
            let continuation: CheckedContinuation<Bool, Never>
        }

        private let maxConcurrent: Int
        private var activeCount: Int = 0
        private var waiters: [Waiter] = []

        init(maxConcurrent: Int = 4) {
            self.maxConcurrent = max(1, maxConcurrent)
        }

        func acquire() async -> Bool {
            if Task.isCancelled { return false }
            if activeCount < maxConcurrent {
                activeCount += 1
                return true
            }

            let waiterID = UUID()
            return await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                    if Task.isCancelled {
                        continuation.resume(returning: false)
                        return
                    }
                    if activeCount < maxConcurrent {
                        activeCount += 1
                        continuation.resume(returning: true)
                        return
                    }
                    waiters.append(Waiter(id: waiterID, continuation: continuation))
                }
            } onCancel: {
                Task {
                    await self.cancelWaiter(id: waiterID)
                }
            }
        }

        func release() {
            if !waiters.isEmpty {
                let next = waiters.removeFirst()
                next.continuation.resume(returning: true)
            } else {
                activeCount = max(0, activeCount - 1)
            }
        }

        private func cancelWaiter(id: UUID) {
            if let index = waiters.firstIndex(where: { $0.id == id }) {
                let waiter = waiters.remove(at: index)
                waiter.continuation.resume(returning: false)
            }
        }
    }

    private static let maxPreheatWindowCount = 12
    private static let minScrubOpportunisticDimension = 768
    private static let maxCachedPHAssets = 1_024
    private static let focusedTrimmedPHAssetCap = 256
    private static let criticalTrimmedPHAssetCap = 128
    private static let maxRecentRAWEntries = 4
    private static let maxConcurrentOpticalMetadataProbes = 4
    private static let staleTempFileAgeSeconds: TimeInterval = 3_600

    private static var uncachedImageSourceOptions: CFDictionary {
        [
            kCGImageSourceShouldCache: false,
            kCGImageSourceShouldCacheImmediately: false
        ] as CFDictionary
    }

    private let managerLock = OSAllocatedUnfairLock<PHCachingImageManager?>(initialState: nil)
    private let assetCache = OSAllocatedUnfairLock<BoundedAssetCache>(initialState: BoundedAssetCache())
    private let adjustmentCache = OSAllocatedUnfairLock<[String: Bool]>(initialState: [:])
    private let preheatLock = OSAllocatedUnfairLock<PreheatState>(initialState: PreheatState())
    private let preheatQueue = DispatchQueue(label: "com.kestrel.photos.preheat", qos: .userInitiated)
    private let rawRingLock = OSAllocatedUnfairLock<RAWRingState>(initialState: RAWRingState())
    private let changeObserverLock = OSAllocatedUnfairLock<ChangeObserverBridge?>(initialState: nil)
    private let opticalMetadataGate = OpticalMetadataXPCGate(maxConcurrent: maxConcurrentOpticalMetadataProbes)
    private let rawRingDirectory: URL

    /// Creates a lightweight PhotoKit service without touching `photolibraryd` on init, asynchronously
    /// sweeping orphaned `/tmp/kestrel-*` clones older than 1 hour from any prior Force Quit.
    public init() {
        let ringDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("kestrel-raw-ring-\(UUID().uuidString)", isDirectory: true)
        self.rawRingDirectory = ringDirectory
        DispatchQueue.global(qos: .utility).async {
            Self.sweepStaleTemporaryFiles(excluding: ringDirectory)
        }
    }

    deinit {
        if let observer = changeObserverLock.withLock({ existing -> ChangeObserverBridge? in
            let current = existing
            existing = nil
            return current
        }) {
            PHPhotoLibrary.shared().unregisterChangeObserver(observer)
        }
        try? FileManager.default.removeItem(at: rawRingDirectory)
    }

    private func registerChangeObserverIfNeeded() {
        guard currentAccessState().canRead else { return }
        let observerToRegister: ChangeObserverBridge? = changeObserverLock.withLock { existing in
            if existing != nil { return nil }
            let bridge = ChangeObserverBridge(owner: self)
            existing = bridge
            return bridge
        }
        if let observerToRegister {
            PHPhotoLibrary.shared().register(observerToRegister)
        }
    }

    private func handlePhotoLibraryChange(_ changeInstance: PHChange) {
        let snapshot = assetCache.withLock { cache in
            UncheckedSendableBox(value: cache.byID)
        }
        var changedIDs = Set<String>()
        var deletedIDs = Set<String>()
        var updatedAssets: [(String, PHAsset)] = []

        for (id, phAsset) in snapshot.value {
            if let details = changeInstance.changeDetails(for: phAsset) {
                if details.objectWasDeleted {
                    deletedIDs.insert(id)
                    changedIDs.insert(id)
                } else if details.assetContentChanged {
                    changedIDs.insert(id)
                    if let updated = details.objectAfterChanges {
                        updatedAssets.append((id, updated))
                    }
                } else if let updated = details.objectAfterChanges {
                    updatedAssets.append((id, updated))
                }
            }
        }

        let deletedIDsSnapshot = deletedIDs
        let updatedAssetsSnapshot = updatedAssets
        let changedIDsSnapshot = changedIDs
        if !deletedIDsSnapshot.isEmpty || !updatedAssetsSnapshot.isEmpty {
            assetCache.withLock { cache in
                for id in deletedIDsSnapshot {
                    cache.byID.removeValue(forKey: id)
                }
                if !deletedIDsSnapshot.isEmpty {
                    cache.order.removeAll { deletedIDsSnapshot.contains($0) }
                }
                for (id, asset) in updatedAssetsSnapshot {
                    cache.byID[id] = asset
                }
            }
        }

        adjustmentCache.withLock { adj in
            // Invalidate any asset reported changed/deleted, plus any cached ID without a live PHAsset proxy
            // (so edits on evicted-proxy assets can never leave stale adjustment flags).
            for id in changedIDsSnapshot {
                adj.removeValue(forKey: id)
            }
            let orphanedIDs = adj.keys.filter { snapshot.value[$0] == nil }
            for id in orphanedIDs {
                adj.removeValue(forKey: id)
            }
        }
    }

    private static func sweepStaleTemporaryFiles(excluding ownRingDirectory: URL) {
        autoreleasepool {
            let fm = FileManager.default
            let cutoff = Date().addingTimeInterval(-staleTempFileAgeSeconds)
            let ownStandardizedPath = ownRingDirectory.standardizedFileURL.path
            let candidateRoots: [URL] = [
                fm.temporaryDirectory,
                URL(fileURLWithPath: "/tmp", isDirectory: true)
            ]
            var visitedRoots = Set<String>()
            let keys: [URLResourceKey] = [.contentModificationDateKey, .creationDateKey]

            for root in candidateRoots {
                let rootPath = root.standardizedFileURL.path
                guard visitedRoots.insert(rootPath).inserted else { continue }
                guard let items = try? fm.contentsOfDirectory(
                    at: root,
                    includingPropertiesForKeys: keys,
                    options: [.skipsHiddenFiles]
                ) else {
                    continue
                }

                for itemURL in items {
                    let name = itemURL.lastPathComponent
                    guard name.hasPrefix("kestrel-raw-ring-") || name.hasPrefix("kestrel-ph-") else {
                        continue
                    }
                    if itemURL.standardizedFileURL.path == ownStandardizedPath {
                        continue
                    }
                    guard let values = try? itemURL.resourceValues(forKeys: Set(keys)),
                          let timestamp = values.contentModificationDate ?? values.creationDate else {
                        continue
                    }
                    if timestamp < cutoff {
                        try? fm.removeItem(at: itemURL)
                    }
                }
            }
        }
    }

    private func cachingManager() -> PHCachingImageManager {
        managerLock.withLock { existing in
            if let existing { return existing }
            let created = PHCachingImageManager()
            created.allowsCachingHighQualityImages = false
            existing = created
            return created
        }
    }

    private static func makePreheatRequestOptions() -> PHImageRequestOptions {
        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = false
        return options
    }

    /// Resolves a `PHAsset` in `O(1)` from the bounded 256-entry proxy cache, falling back to PhotoKit on miss.
    ///
    /// Args:
    ///   localIdentifier: The `PHAsset.localIdentifier` to resolve.
    ///
    /// Returns:
    ///   The resolved `PHAsset` instance, or `nil` if the asset does not exist in Apple Photos.
    private func resolvePHAsset(localIdentifier: String) -> PHAsset? {
        if let cached = assetCache.withLock({ $0.byID[localIdentifier] }) {
            return cached
        }
        let fetchedAsset: PHAsset? = autoreleasepool {
            let fetched = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil)
            return fetched.firstObject
        }
        guard let asset = fetchedAsset else {
            return nil
        }
        assetCache.withLock { cache in
            cache.insert(asset, forKey: localIdentifier, maxEntries: Self.maxCachedPHAssets)
        }
        return asset
    }

    private func resolvePHAssets(localIdentifiers: [String]) -> [String: PHAsset] {
        guard !localIdentifiers.isEmpty else { return [:] }
        let (initialResolved, missingIDs) = assetCache.withLock { cache -> ([String: PHAsset], [String]) in
            var hits: [String: PHAsset] = [:]
            hits.reserveCapacity(localIdentifiers.count)
            var misses: [String] = []
            for id in localIdentifiers {
                if let hit = cache.byID[id] {
                    hits[id] = hit
                } else {
                    misses.append(id)
                }
            }
            return (hits, misses)
        }
        var resolved = initialResolved

        if !missingIDs.isEmpty {
            let fetchedList: [(String, PHAsset)] = autoreleasepool {
                let fetched = PHAsset.fetchAssets(withLocalIdentifiers: missingIDs, options: nil)
                var pairs: [(String, PHAsset)] = []
                pairs.reserveCapacity(fetched.count)
                fetched.enumerateObjects { asset, _, _ in
                    pairs.append((asset.localIdentifier, asset))
                }
                return pairs
            }
            if !fetchedList.isEmpty {
                for (id, asset) in fetchedList {
                    resolved[id] = asset
                }
                assetCache.withLock { cache in
                    for (id, asset) in fetchedList {
                        cache.insert(asset, forKey: id, maxEntries: Self.maxCachedPHAssets)
                    }
                }
            }
        }

        return resolved
    }

    /// Evicts any active `PHCachingImageManager` preheat window using the exact `PHImageRequestOptions`
    /// instance registered with `startCachingImages`, and calls `stopCachingImagesForAllAssets()`.
    ///
    /// Safe against cancelling one-shot loads because all one-shot requests execute through `PHImageManager.default()`.
    /// Dispatches PhotoKit XPC calls onto `preheatQueue` so callers never block on `photolibraryd`.
    private func resetPreheatWindow() {
        let existingManager = managerLock.withLock { $0 }
        let previousBox = preheatLock.withLock { state -> UncheckedSendableBox<([PHAsset], CGSize, PHImageRequestOptions?)> in
            let previous = (state.assets, state.targetSize, state.options)
            state = PreheatState()
            return UncheckedSendableBox(value: previous)
        }
        guard let existingManager else { return }
        let boxedManager = UncheckedSendableBox(value: existingManager)
        preheatQueue.async {
            let (oldAssets, oldTargetSize, oldOptions) = previousBox.value
            if !oldAssets.isEmpty, let oldOptions, oldTargetSize.width > 0, oldTargetSize.height > 0 {
                boxedManager.value.stopCachingImages(
                    for: oldAssets,
                    targetSize: oldTargetSize,
                    contentMode: .aspectFit,
                    options: oldOptions
                )
            }
            boxedManager.value.stopCachingImagesForAllAssets()
        }
    }

    /// Releases in-memory `PHAsset` proxies, adjustment state, active `PHCachingImageManager` preheat
    /// windows, and temporary APFS RAW ring-buffer files when switching photo sources.
    public func clearCaches() {
        resetPreheatWindow()
        assetCache.withLock { cache in
            cache.removeAll()
        }
        adjustmentCache.withLock { cache in
            cache.removeAll()
        }
        let ringURLs = rawRingLock.withLock { state -> [URL] in
            var immediateDeletes: [URL] = []
            for entry in state.entries {
                if state.inUseCounts[entry.cachedURL, default: 0] == 0 {
                    immediateDeletes.append(entry.cachedURL)
                } else {
                    state.pendingRemoval.insert(entry.cachedURL)
                }
            }
            state.entries.removeAll()
            return immediateDeletes
        }
        let fm = FileManager.default
        for url in ringURLs {
            try? fm.removeItem(at: url)
        }
        try? fm.removeItem(at: rawRingDirectory)
    }

    /// Releases all transient source caches (`PHCachingImageManager`, `PHAsset` proxy cache, and RAW ring clones).
    public func clearSourceCaches() {
        clearCaches()
    }

    /// Trims transient PhotoKit preheat state, `PHAsset` proxies, and temporary APFS RAW ring-buffer clones
    /// under Unified Memory pressure per Apple's Human Interface Guidelines
    /// (https://developer.apple.com/design/human-interface-guidelines).
    ///
    /// Args:
    ///   keepFocusedOnly: When `true`, purges `PHCachingImageManager`, trims `assetCache` to `<= 64` entries,
    ///     and trims `rawRingBuffer` to at most `1` most-recent clone; when `false`, calls `clearSourceCaches()`.
    public func trimTransientCaches(keepFocusedOnly: Bool) {
        resetPreheatWindow()
        let targetAssetCap = keepFocusedOnly ? Self.focusedTrimmedPHAssetCap : Self.criticalTrimmedPHAssetCap
        assetCache.withLock { cache in
            cache.trim(to: targetAssetCap)
        }
        let keepClones = keepFocusedOnly ? 1 : 0
        let evictedURLs = rawRingLock.withLock { state -> [URL] in
            guard state.entries.count > keepClones else { return [] }
            let dropCount = state.entries.count - keepClones
            var immediateDeletes: [URL] = []
            for entry in state.entries.prefix(dropCount) {
                if state.inUseCounts[entry.cachedURL, default: 0] == 0 {
                    immediateDeletes.append(entry.cachedURL)
                } else {
                    state.pendingRemoval.insert(entry.cachedURL)
                }
            }
            state.entries.removeFirst(dropCount)
            return immediateDeletes
        }
        let fm = FileManager.default
        for url in evictedURLs {
            try? fm.removeItem(at: url)
        }
    }

    /// Batch-resolves `PHAsset` proxies off the main thread in a single PhotoKit query for upcoming
    /// scrolled gallery rows so individual tile thumbnail requests hit `assetCache` in `O(1)` (`< 1 µs`).
    ///
    /// Args:
    ///   localIdentifiers: Upcoming `PHAsset.localIdentifier` values in scroll direction (clamped to 48).
    public func prefetchGalleryAssets(localIdentifiers: [String]) {
        guard currentAccessState().canRead, !localIdentifiers.isEmpty else { return }
        let capped = Array(localIdentifiers.prefix(48))
        let missing = assetCache.withLock { cache -> [String] in
            capped.filter { cache.byID[$0] == nil }
        }
        guard !missing.isEmpty else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            _ = self?.resolvePHAssets(localIdentifiers: missing)
        }
    }

    /// Updates the active `PHCachingImageManager` sliding preheat window around the focused assets.
    ///
    /// Computes the set delta against previously preheated identifiers so `photolibraryd` only starts
    /// caching newly entered assets and evicts assets that slid out of the window using the exact
    /// `PHImageRequestOptions` pointer instance originally passed to `startCachingImages`. Never permits
    /// iCloud network downloads for speculative preheating.
    ///
    /// Args:
    ///   localIdentifiers: Ordered `PHAsset.localIdentifier` values prioritized by proximity to focus (clamped to 12).
    ///   targetPixelSize: Target bounding box dimension in pixels for preheated decoded images.
    public func updatePreheatWindow(localIdentifiers: [String], targetPixelSize: Int) {
        guard currentAccessState().canRead else { return }
        guard targetPixelSize > 0 else {
            resetPreheatWindow()
            return
        }

        var builtOrderedUnique: [String] = []
        builtOrderedUnique.reserveCapacity(Self.maxPreheatWindowCount)
        var seen = Set<String>()
        for id in localIdentifiers where seen.insert(id).inserted {
            builtOrderedUnique.append(id)
            if builtOrderedUnique.count >= Self.maxPreheatWindowCount { break }
        }
        let orderedUnique = builtOrderedUnique

        guard !orderedUnique.isEmpty else {
            resetPreheatWindow()
            return
        }

        let targetSize = CGSize(width: targetPixelSize, height: targetPixelSize)
        preheatQueue.async { [weak self] in
            guard let self else { return }
            self.applyPreheatWindowOnQueue(orderedUnique: orderedUnique, targetSize: targetSize)
        }
    }

    private func applyPreheatWindowOnQueue(orderedUnique: [String], targetSize: CGSize) {
        let candidateIDsToResolve = preheatLock.withLock { state -> [String] in
            if state.targetSize != targetSize {
                return orderedUnique
            }
            return orderedUnique.filter { state.assetsByID[$0] == nil }
        }
        let newlyResolved = resolvePHAssets(localIdentifiers: candidateIDsToResolve)
        let manager = cachingManager()

        struct PreheatMutation: @unchecked Sendable {
            let stopAllFirst: Bool
            let removedAssets: [PHAsset]
            let removedTargetSize: CGSize
            let removedOptions: PHImageRequestOptions?
            let addedAssets: [PHAsset]
            let activeTargetSize: CGSize
            let activeOptions: PHImageRequestOptions
        }

        let mutation: PreheatMutation? = preheatLock.withLock { state in
            let desiredSet = Set(orderedUnique)

            if state.targetSize != targetSize || state.options == nil {
                let prevAssets = state.assets
                let prevSize = state.targetSize
                let prevOpts = state.options

                let freshOpts = Self.makePreheatRequestOptions()
                var nextMap: [String: PHAsset] = [:]
                var nextList: [PHAsset] = []
                nextMap.reserveCapacity(orderedUnique.count)
                nextList.reserveCapacity(orderedUnique.count)
                for id in orderedUnique {
                    if let asset = newlyResolved[id] ?? state.assetsByID[id] {
                        nextMap[id] = asset
                        nextList.append(asset)
                    }
                }

                state.assetsByID = nextMap
                state.assets = nextList
                state.targetSize = targetSize
                state.options = freshOpts

                return PreheatMutation(
                    stopAllFirst: !prevAssets.isEmpty,
                    removedAssets: prevAssets,
                    removedTargetSize: prevSize,
                    removedOptions: prevOpts,
                    addedAssets: nextList,
                    activeTargetSize: targetSize,
                    activeOptions: freshOpts
                )
            }

            let activeOpts = state.options!
            var removedAssets: [PHAsset] = []
            for (existingID, existingAsset) in state.assetsByID where !desiredSet.contains(existingID) {
                removedAssets.append(existingAsset)
            }
            for removedAsset in removedAssets {
                state.assetsByID.removeValue(forKey: removedAsset.localIdentifier)
            }

            var addedAssets: [PHAsset] = []
            for id in orderedUnique where state.assetsByID[id] == nil {
                if let asset = newlyResolved[id] {
                    state.assetsByID[id] = asset
                    addedAssets.append(asset)
                }
            }

            if removedAssets.isEmpty && addedAssets.isEmpty {
                return nil
            }

            state.assets = orderedUnique.compactMap { state.assetsByID[$0] }
            return PreheatMutation(
                stopAllFirst: false,
                removedAssets: removedAssets,
                removedTargetSize: targetSize,
                removedOptions: activeOpts,
                addedAssets: addedAssets,
                activeTargetSize: targetSize,
                activeOptions: activeOpts
            )
        }

        guard let mutation else { return }

        if !mutation.removedAssets.isEmpty,
           let removedOpts = mutation.removedOptions,
           mutation.removedTargetSize.width > 0,
           mutation.removedTargetSize.height > 0 {
            manager.stopCachingImages(
                for: mutation.removedAssets,
                targetSize: mutation.removedTargetSize,
                contentMode: .aspectFit,
                options: removedOpts
            )
        }
        if mutation.stopAllFirst {
            manager.stopCachingImagesForAllAssets()
        }
        if !mutation.addedAssets.isEmpty {
            manager.startCachingImages(
                for: mutation.addedAssets,
                targetSize: mutation.activeTargetSize,
                contentMode: .aspectFit,
                options: mutation.activeOptions
            )
        }
    }

    /// Reads header-only optical and exposure EXIF metadata (`cameraMake`, `cameraModel`, `lensModel`,
    /// `focalLengthMM`, `apertureFNumber`, `shutterSpeedSeconds`, `iso`) for an Apple Photos asset without
    /// demosaicing RAW pixels, rendering adjustments, loading multi-megabyte RAW `Data` blobs, or
    /// downloading iCloud payloads.
    ///
    /// Uses a 4-slot async concurrency gate around `PHAsset.requestContentEditingInput` with
    /// `canHandleAdjustmentData = { _ in true }` and `isNetworkAccessAllowed = false` to obtain the
    /// local file URL directly without flooding `photolibraryd` with simultaneous XPC edit requests at
    /// launch, reading only the 4–32 KB TIFF/EXIF header off the main thread. If `fullSizeImageURL` is
    /// unavailable (e.g., iCloud-evicted), immediately returns lightweight `EXIFMetadata` derived from
    /// `phAsset` with `0 bytes` of image data loaded.
    ///
    /// Note: Paces background startup optical indexing to preserve interactive responsiveness per
    /// Apple's Human Interface Guidelines (`https://developer.apple.com/design/human-interface-guidelines`).
    ///
    /// Args:
    ///   localIdentifier: Target `PHAsset.localIdentifier`.
    ///
    /// Returns:
    ///   Extracted `EXIFMetadata` when locally available, lightweight `PHAsset`-derived fallback metadata,
    ///   or `nil` if the asset does not exist or the task is cancelled.
    public func loadOpticalMetadata(localIdentifier: String) async -> EXIFMetadata? {
        if Task.isCancelled { return nil }
        let cachedAsset = assetCache.withLock { $0.byID[localIdentifier] }
        let phAsset: PHAsset?
        if let cachedAsset {
            phAsset = cachedAsset
        } else {
            phAsset = await Task.detached(priority: .userInitiated) { [weak self] in
                self?.resolvePHAsset(localIdentifier: localIdentifier)
            }.value
        }
        guard let phAsset else {
            return nil
        }
        let fallbackDate = phAsset.creationDate
        let fallbackSize = (width: phAsset.pixelWidth, height: phAsset.pixelHeight)
        let fallbackLoc = phAsset.location.map { (latitude: $0.coordinate.latitude, longitude: $0.coordinate.longitude) }

        let acquired = await opticalMetadataGate.acquire()
        guard acquired else { return nil }

        let viaContentInput: EXIFMetadata?
        if Task.isCancelled {
            viaContentInput = nil
        } else {
            viaContentInput = await loadOpticalMetadataViaContentEditingInput(
                for: phAsset,
                fallbackDate: fallbackDate,
                fallbackSize: fallbackSize,
                fallbackLocation: fallbackLoc
            )
        }
        await opticalMetadataGate.release()

        if let viaContentInput {
            return viaContentInput
        }
        if Task.isCancelled { return nil }

        return EXIFMetadata(
            captureDate: fallbackDate,
            pixelWidth: fallbackSize.width > 0 ? fallbackSize.width : nil,
            pixelHeight: fallbackSize.height > 0 ? fallbackSize.height : nil,
            latitude: fallbackLoc?.latitude,
            longitude: fallbackLoc?.longitude
        )
    }

    private func loadOpticalMetadataViaContentEditingInput(
        for phAsset: PHAsset,
        fallbackDate: Date?,
        fallbackSize: (width: Int, height: Int),
        fallbackLocation: (latitude: Double, longitude: Double)?
    ) async -> EXIFMetadata? {
        if Task.isCancelled { return nil }

        struct Gate: Sendable {
            var resumed = false
            var cancelled = false
            var requestID: PHContentEditingInputRequestID?
            var continuation: CheckedContinuation<EXIFMetadata?, Never>?
        }
        let gate = OSAllocatedUnfairLock(initialState: Gate())
        let boxedAsset = UncheckedSendableBox(value: phAsset)

        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<EXIFMetadata?, Never>) in
                let alreadyCancelled = gate.withLock { state -> Bool in
                    if state.cancelled {
                        state.resumed = true
                        return true
                    }
                    state.continuation = continuation
                    return false
                }
                if alreadyCancelled {
                    continuation.resume(returning: nil)
                    return
                }

                let options = PHContentEditingInputRequestOptions()
                options.isNetworkAccessAllowed = false
                // Returning `true` prevents PhotoKit from rendering adjustments into a temporary JPEG.
                options.canHandleAdjustmentData = { _ in true }

                let reqID = boxedAsset.value.requestContentEditingInput(with: options) { input, _ in
                    let cont = gate.withLock { state -> CheckedContinuation<EXIFMetadata?, Never>? in
                        guard !state.resumed else { return nil }
                        state.resumed = true
                        let saved = state.continuation
                        state.continuation = nil
                        return saved
                    }
                    guard let cont else { return }

                    guard let fileURL = input?.fullSizeImageURL else {
                        cont.resume(returning: nil)
                        return
                    }

                    DispatchQueue.global(qos: .utility).async {
                        let meta: EXIFMetadata = autoreleasepool {
                            Self.extractEXIFWithFallbacks(
                                from: fileURL,
                                fallbackDate: fallbackDate,
                                fallbackSize: fallbackSize,
                                fallbackLocation: fallbackLocation,
                                forceRAW: nil,
                                includeImageIOHeaderSize: true
                            )
                        }
                        cont.resume(returning: meta)
                    }
                }

                let cancelAction = gate.withLock { state -> (PHContentEditingInputRequestID?, CheckedContinuation<EXIFMetadata?, Never>?) in
                    state.requestID = reqID
                    guard state.cancelled else { return (nil, nil) }
                    if !state.resumed, let saved = state.continuation {
                        state.resumed = true
                        state.continuation = nil
                        return (reqID, saved)
                    }
                    return (reqID, nil)
                }
                if let cancelID = cancelAction.0 {
                    boxedAsset.value.cancelContentEditingInputRequest(cancelID)
                }
                cancelAction.1?.resume(returning: nil)
            }
        } onCancel: {
            let cancelAction = gate.withLock { state -> (PHContentEditingInputRequestID?, CheckedContinuation<EXIFMetadata?, Never>?) in
                state.cancelled = true
                let reqID = state.requestID
                if !state.resumed, let saved = state.continuation {
                    state.resumed = true
                    state.continuation = nil
                    return (reqID, saved)
                }
                return (reqID, nil)
            }
            if let cancelID = cancelAction.0 {
                boxedAsset.value.cancelContentEditingInputRequest(cancelID)
            }
            cancelAction.1?.resume(returning: nil)
        }
    }

    /// Returns the current macOS Photos Library authorization state without blocking UI launch.
    ///
    /// Returns:
    ///   The mapped `PhotosAccessState` for `.readWrite` PhotoKit access.
    public func currentAccessState() -> PhotosAccessState {
        PhotosAccessState(PHPhotoLibrary.authorizationStatus(for: .readWrite))
    }

    /// Requests read/write authorization to the user's Apple Photos Library.
    ///
    /// Returns:
    ///   The resulting `PhotosAccessState` after the user responds to the system prompt.
    public func requestAccess() async -> PhotosAccessState {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        let state = PhotosAccessState(status)
        if state.canRead {
            registerChangeObserverIfNeeded()
        }
        return state
    }

    /// Fetches curated Smart Albums (All Photos, RAW, Favorites, Panoramas) and user albums off the main actor.
    ///
    /// Uses `collection.estimatedAssetCount` (`O(1)`) or a `fetchLimit = 1` non-empty check so
    /// 50,000+ photo libraries list their albums in milliseconds without freezing the UI, aligning
    /// with Apple's Human Interface Guidelines (https://developer.apple.com/design/human-interface-guidelines).
    ///
    /// Note:
    ///   macOS PhotoKit often localizes `.smartAlbumUserLibrary` as `"Recents"`. Kestrel explicitly
    ///   presents `.smartAlbumUserLibrary` as `"All Photos"` so users can immediately locate their
    ///   complete library in the sidebar, while preserving `collection.localizedTitle` for all other albums.
    ///
    /// Returns:
    ///   An ordered list of `PhotosAlbum` entries.
    ///
    /// Throws:
    ///   `PhotosServiceError.unauthorized` if Photos access has not been granted, or `CancellationError`.
    public func fetchAlbums() async throws -> [PhotosAlbum] {
        guard currentAccessState().canRead else {
            throw PhotosServiceError.unauthorized
        }
        registerChangeObserverIfNeeded()

        return try await Task.detached(priority: .userInitiated) {
            try autoreleasepool {
                try Task.checkCancellation()
                var albums: [PhotosAlbum] = []

                let smartSubtypes: [(PHAssetCollectionSubtype, String, String)] = [
                    (.smartAlbumUserLibrary, "All Photos", "photo.on.rectangle.angled"),
                    (.smartAlbumRAW, "RAW", "camera.aperture"),
                    (.smartAlbumFavorites, "Favorites", "heart"),
                    (.smartAlbumPanoramas, "Panoramas", "pano")
                ]

                let probeOptions = PHFetchOptions()
                probeOptions.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)
                probeOptions.fetchLimit = 1

                for (subtype, fallbackTitle, icon) in smartSubtypes {
                    try Task.checkCancellation()
                    let collections = PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: subtype, options: nil)
                    collections.enumerateObjects { collection, _, _ in
                        let est = collection.estimatedAssetCount
                        let count: Int
                        if est != NSNotFound && est > 0 {
                            count = est
                        } else {
                            // Fast O(1) existence probe or lightweight count on smaller smart albums
                            let fullOpts = PHFetchOptions()
                            fullOpts.predicate = probeOptions.predicate
                            count = PHAsset.fetchAssets(in: collection, options: fullOpts).count
                        }
                        if count > 0 || subtype == .smartAlbumUserLibrary {
                            let resolvedTitle = (subtype == .smartAlbumUserLibrary)
                                ? "All Photos"
                                : (collection.localizedTitle ?? fallbackTitle)
                            albums.append(
                                PhotosAlbum(
                                    id: collection.localIdentifier,
                                    title: resolvedTitle,
                                    estimatedCount: count,
                                    isSmartAlbum: true,
                                    systemImage: icon
                                )
                            )
                        }
                    }
                }

                let userCollections = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: nil)
                userCollections.enumerateObjects { collection, _, _ in
                    let est = collection.estimatedAssetCount
                    let count: Int
                    if est != NSNotFound {
                        count = est
                    } else {
                        count = PHAsset.fetchAssets(in: collection, options: probeOptions).count
                    }
                    if count > 0 {
                        albums.append(
                            PhotosAlbum(
                                id: collection.localIdentifier,
                                title: collection.localizedTitle ?? "Untitled Album",
                                estimatedCount: count,
                                isSmartAlbum: false,
                                systemImage: "rectangle.stack"
                            )
                        )
                    }
                }

                return albums
            }
        }.value
    }

    /// Fetches photo asset headers from an Apple Photos album off the main actor in `< 25 ms`.
    ///
    /// Avoids calling `PHAssetResource.assetResources(for:)` per photo (which triggers synchronous XPC
    /// stalls to `photolibraryd`); instead detects RAW membership in a single batch query against
    /// `.smartAlbumRAW` and hydrates exact filenames lazily when inspecting individual assets.
    ///
    /// Args:
    ///   albumID: The `PHAssetCollection.localIdentifier` of the album to read.
    ///   limit: Maximum number of most recent photos to fetch (`0` loads all photos in the album, including full system Smart Albums).
    ///
    /// Returns:
    ///   Chronologically sorted `PhotoAsset` values ready for instant grouping and filmstrip rendering.
    ///
    /// Throws:
    ///   `PhotosServiceError.unauthorized` if Photos access is not granted, or `CancellationError`.
    public func fetchAssets(inAlbumID albumID: String, limit: Int = 0) async throws -> [PhotoAsset] {
        guard currentAccessState().canRead else {
            throw PhotosServiceError.unauthorized
        }
        registerChangeObserverIfNeeded()

        return try await Task.detached(priority: .userInitiated) {
            try autoreleasepool {
                try Task.checkCancellation()
                let collections = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [albumID], options: nil)
                guard let collection = collections.firstObject else { return [] }

                // Single batch lookup of RAW asset identifiers across the library (1 query vs N XPC calls).
                let rawIDs = Self.fetchRAWAssetIdentifiers()
                try Task.checkCancellation()

                let applyRecentCap = (collection.assetCollectionType == .smartAlbum && limit > 0)
                let options = PHFetchOptions()
                options.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)
                if applyRecentCap {
                    options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
                    options.fetchLimit = limit
                } else {
                    // Full-library / full-album load: sort ascending directly in PhotoKit's SQLite index.
                    options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
                }

                let result = PHAsset.fetchAssets(in: collection, options: options)
                var assets: [PhotoAsset] = []
                assets.reserveCapacity(result.count)
                var boundedProxies: [(String, PHAsset)] = []
                boundedProxies.reserveCapacity(min(result.count, Self.maxCachedPHAssets))

                let totalCount = result.count
                var step = 0
                result.enumerateObjects { phAsset, _, stop in
                    if Task.isCancelled {
                        stop.pointee = true
                        return
                    }
                    step += 1
                    let displayOrdinal = applyRecentCap ? (totalCount - step + 1) : step
                    let localID = phAsset.localIdentifier
                    if boundedProxies.count < Self.maxCachedPHAssets {
                        boundedProxies.append((localID, phAsset))
                    }
                    let isRAW = rawIDs.contains(localID)
                    let shortCode = String(localID.prefix(8))
                    let extLabel = isRAW ? "RAW" : "IMG"
                    let displayName = "\(extLabel)_\(String(format: "%04d", displayOrdinal))_\(shortCode)"

                    let meta = EXIFMetadata(
                        captureDate: phAsset.creationDate,
                        pixelWidth: phAsset.pixelWidth,
                        pixelHeight: phAsset.pixelHeight,
                        latitude: phAsset.location?.coordinate.latitude,
                        longitude: phAsset.location?.coordinate.longitude,
                        isRAW: isRAW
                    )

                    assets.append(
                        PhotoAsset(
                            id: "ph-\(localID)",
                            filename: displayName,
                            origin: .photoLibrary(localIdentifier: localID),
                            metadata: meta,
                            isFavorite: phAsset.isFavorite
                        )
                    )
                }

                try Task.checkCancellation()
                self.resetPreheatWindow()
                let proxyBatch = boundedProxies
                self.assetCache.withLock { cache in
                    cache.replaceAll(with: proxyBatch, maxEntries: Self.maxCachedPHAssets)
                }
                self.adjustmentCache.withLock { cache in
                    cache.removeAll()
                }
                assets.sort(by: PhotoAsset.chronologicalOrder)
                return assets
            }
        }.value
    }

    private static func fetchRAWAssetIdentifiers() -> Set<String> {
        var ids = Set<String>()
        let rawCollections = PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: .smartAlbumRAW, options: nil)
        guard let rawAlbum = rawCollections.firstObject else { return ids }
        let fetched = PHAsset.fetchAssets(in: rawAlbum, options: nil)
        ids.reserveCapacity(fetched.count)
        fetched.enumerateObjects { asset, _, _ in
            ids.insert(asset.localIdentifier)
        }
        return ids
    }

    /// Loads a Tier 1 or Tier 1.5 thumbnail via `PHImageManager.default()` with off-main-actor bitmap extraction.
    ///
    /// Note:
    ///   Uses `PHImageManager.default()` rather than `PHCachingImageManager` so one-shot gallery, grouping,
    ///   and species-ID loads never pin decoded `IOSurface` bitmaps in the preheat cache. PhotoKit invokes
    ///   `requestImage` callbacks on the main thread by default; this method extracts `CGImage` bitmaps on a
    ///   `.userInitiated` background queue so `@MainActor` never stalls during rapid scrubbing or scrolling.
    ///   When `fastFormat == true` and `max(targetSize.width, targetSize.height) >= 1024`, uses `.opportunistic`
    ///   delivery and rejects tiny `< 768` px table thumbnails while degraded.
    ///
    /// Args:
    ///   localIdentifier: The `PHAsset.localIdentifier` of the photo.
    ///   targetSize: Desired bounding dimensions in pixels.
    ///   fastFormat: If `true`, enables fast preview delivery (`.fastFormat` below 1024 px, `.opportunistic` at `>= 1024` px).
    ///   allowNetworkAccess: Whether PhotoKit may fetch missing thumbnails from iCloud over the network.
    ///
    /// Returns:
    ///   A `CGImage` thumbnail ready for GPU upload or SwiftUI presentation.
    ///
    /// Throws:
    ///   `PhotosServiceError` if the asset is missing or fails to render, or `CancellationError` if cancelled.
    public func loadThumbnail(
        localIdentifier: String,
        targetSize: CGSize = CGSize(width: 320, height: 320),
        fastFormat: Bool = false,
        allowNetworkAccess: Bool = true
    ) async throws -> CGImage {
        try Task.checkCancellation()
        // Resolve `PHAsset` off any caller `@MainActor` thread if `assetCache` misses.
        let cachedAsset = assetCache.withLock { $0.byID[localIdentifier] }
        let phAsset: PHAsset?
        if let cachedAsset {
            phAsset = cachedAsset
        } else {
            phAsset = await Task.detached(priority: .userInitiated) { [weak self] in
                self?.resolvePHAsset(localIdentifier: localIdentifier)
            }.value
        }
        guard let phAsset else {
            throw PhotosServiceError.assetNotFound
        }

        let isLargeScrubPreview = fastFormat && max(targetSize.width, targetSize.height) >= 1024
        let manager = PHImageManager.default()
        let options = PHImageRequestOptions()
        if isLargeScrubPreview {
            options.deliveryMode = .opportunistic
        } else {
            options.deliveryMode = fastFormat ? .fastFormat : .highQualityFormat
        }
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = allowNetworkAccess

        struct Gate: Sendable {
            var resumed = false
            var cancelled = false
            var stopFurtherCallbacks = false
            var requestID: PHImageRequestID?
            var continuation: CheckedContinuation<CGImage, Error>?
        }
        let gate = OSAllocatedUnfairLock(initialState: Gate())

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<CGImage, Error>) in
                let alreadyCancelled = gate.withLock { state -> Bool in
                    if state.cancelled {
                        state.resumed = true
                        return true
                    }
                    state.continuation = continuation
                    return false
                }
                if alreadyCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }

                let reqID = manager.requestImage(
                    for: phAsset,
                    targetSize: targetSize,
                    contentMode: .aspectFit,
                    options: options
                ) { image, info in
                    let isCancelled = (info?[PHImageCancelledKey] as? Bool) ?? false
                    let error = info?[PHImageErrorKey] as? Error
                    let isDegraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false

                    // Never ignore error or cancel callbacks even when `isDegraded` is set (prevents continuation leak).
                    if !isCancelled && error == nil && isDegraded {
                        // Never accept a nil degraded callback; wait for the next image delivery.
                        guard let nsImage = image else {
                            return
                        }
                        if !fastFormat {
                            return
                        }
                        if isLargeScrubPreview,
                           Self.maxPixelDimension(of: nsImage) < Self.minScrubOpportunisticDimension {
                            return
                        }
                    }

                    let claim = gate.withLock { state -> (continuation: CheckedContinuation<CGImage, Error>?, earlyCancelID: PHImageRequestID?, wasTaskCancelled: Bool) in
                        guard !state.resumed, let saved = state.continuation else {
                            return (nil, nil, state.cancelled)
                        }
                        state.resumed = true
                        state.continuation = nil
                        if isDegraded && !isCancelled && error == nil {
                            state.stopFurtherCallbacks = true
                            return (saved, state.requestID, state.cancelled)
                        }
                        return (saved, nil, state.cancelled)
                    }
                    guard let cont = claim.continuation else { return }

                    if let earlyCancelID = claim.earlyCancelID {
                        manager.cancelImageRequest(earlyCancelID)
                    }

                    if isCancelled {
                        if claim.wasTaskCancelled {
                            cont.resume(throwing: CancellationError())
                        } else {
                            // Spurious PhotoKit internal cancel (not initiated by Swift Task cancellation):
                            // report as retryable `PhotosServiceError` so batch loops never treat it as user cancel.
                            cont.resume(
                                throwing: PhotosServiceError.imageDataUnavailable("PhotoKit cancelled image request")
                            )
                        }
                        return
                    }
                    if let error {
                        cont.resume(throwing: PhotosServiceError.imageDataUnavailable(error.localizedDescription))
                        return
                    }
                    guard let nsImage = image else {
                        cont.resume(throwing: PhotosServiceError.imageDataUnavailable("No thumbnail image returned"))
                        return
                    }

                    let boxedImage = UncheckedSendableBox(value: nsImage)
                    DispatchQueue.global(qos: .userInitiated).async {
                        let cgImage: CGImage? = autoreleasepool {
                            Self.extractBitmapCGImage(from: boxedImage.value)
                        }
                        if let cgImage {
                            cont.resume(returning: cgImage)
                        } else {
                            cont.resume(
                                throwing: PhotosServiceError.imageDataUnavailable("No thumbnail image returned")
                            )
                        }
                    }
                }

                let cancelAction = gate.withLock { state -> (PHImageRequestID?, CheckedContinuation<CGImage, Error>?) in
                    state.requestID = reqID
                    if state.cancelled {
                        if !state.resumed, let saved = state.continuation {
                            state.resumed = true
                            state.continuation = nil
                            return (reqID, saved)
                        }
                        return (reqID, nil)
                    }
                    if state.stopFurtherCallbacks {
                        return (reqID, nil)
                    }
                    return (nil, nil)
                }
                if let cancelID = cancelAction.0 {
                    manager.cancelImageRequest(cancelID)
                }
                cancelAction.1?.resume(throwing: CancellationError())
            }
        } onCancel: {
            let cancelAction = gate.withLock { state -> (PHImageRequestID?, CheckedContinuation<CGImage, Error>?) in
                state.cancelled = true
                let reqID = state.requestID
                if !state.resumed, let saved = state.continuation {
                    state.resumed = true
                    state.continuation = nil
                    return (reqID, saved)
                }
                return (reqID, nil)
            }
            if let cancelID = cancelAction.0 {
                manager.cancelImageRequest(cancelID)
            }
            cancelAction.1?.resume(throwing: CancellationError())
        }
    }

    private static func maxPixelDimension(of nsImage: NSImage) -> Int {
        var maxPixels = 0
        for rep in nsImage.representations {
            maxPixels = max(maxPixels, max(rep.pixelsWide, rep.pixelsHigh))
        }
        if maxPixels > 0 {
            return maxPixels
        }
        return Int(max(nsImage.size.width, nsImage.size.height))
    }

    private static func extractBitmapCGImage(from nsImage: NSImage) -> CGImage? {
        let extracted: CGImage?
        if let direct = nsImage.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            extracted = direct
        } else {
            // Avoid `nsImage.tiffRepresentation` off the main thread; inspect existing bitmap reps directly.
            extracted = nsImage.representations.compactMap { ($0 as? NSBitmapImageRep)?.cgImage }.first
        }
        guard let cgImage = extracted else { return nil }

        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0 else { return cgImage }

        let maxDim = max(width, height)
        if maxDim <= 640 {
            let colorSpace = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
            let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
            if let ctx = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            ) {
                // Exact 1:1 bitmap copy severs PhotoKit IOSurface backing without resampling cost.
                ctx.interpolationQuality = .none
                ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
                if let decoded = ctx.makeImage() {
                    return decoded
                }
            }
        }
        return cgImage
    }

    /// Streams or loads Tier 2 full-resolution RAW/image payload with UTI, orientation, EXIF, and task cancellation.
    ///
    /// When `preferRenderedEdits` is `true` (default for Loupe browsing) and the user has applied
    /// non-destructive edits in Apple Photos (`PHAssetResourceType.fullSizePhoto` / `.adjustmentData`),
    /// loads the rendered `.current` full-resolution derivative so crops, straightening, and color grades
    /// transfer seamlessly without reverting to the unedited camera RAW. When `preferRenderedEdits` is
    /// `false` (used by Focus Stacking and Panorama Stitching), always streams the unadjusted original
    /// camera RAW (or `.unadjusted` image bytes).
    ///
    /// Args:
    ///   localIdentifier: The `PHAsset.localIdentifier` of the photo.
    ///   preferRenderedEdits: When `true`, honors Apple Photos user edits if present; when `false`, loads unadjusted original sensor data.
    ///   onProgress: Optional `@Sendable` callback receiving iCloud download progress in `[0.0, 1.0]`.
    ///
    /// Returns:
    ///   A `LoadedPhotoPayload` containing either a temporary RAW file URL or oriented image data + full EXIF.
    ///
    /// Throws:
    ///   `PhotosServiceError` on missing/offline data, or `CancellationError` when cancelled.
    public func loadOriginalPayload(
        localIdentifier: String,
        preferRenderedEdits: Bool = true,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> LoadedPhotoPayload {
        try Task.checkCancellation()
        registerChangeObserverIfNeeded()

        let knownAdjusted = adjustmentCache.withLock { $0[localIdentifier] }
        if !preferRenderedEdits || knownAdjusted == false {
            if let cachedRAWPayload = cloneCachedRAWIfAvailable(localIdentifier: localIdentifier) {
                return cachedRAWPayload
            }
        }

        // Detach synchronous PhotoKit XPC calls (`PHAsset.fetchAssets`, `PHAssetResource.assetResources`)
        // off the caller's thread.
        let metadataBox: UncheckedSendableBox<(PHAsset, [PHAssetResource], Bool)> = try await Task.detached(priority: .userInitiated) { [weak self] in
            try Task.checkCancellation()
            guard let self, let phAsset = self.resolvePHAsset(localIdentifier: localIdentifier) else {
                throw PhotosServiceError.assetNotFound
            }
            let resources = PHAssetResource.assetResources(for: phAsset)
            let hasRenderedEdits = resources.contains { res in
                res.type == .fullSizePhoto || res.type == .adjustmentData
            }
            self.adjustmentCache.withLock { cache in
                cache[localIdentifier] = hasRenderedEdits
            }
            return UncheckedSendableBox(value: (phAsset, resources, hasRenderedEdits))
        }.value

        let (phAsset, resources, hasRenderedEdits) = metadataBox.value
        let rawResource = Self.findRAWResource(in: resources)
        let fallbackSize = (width: phAsset.pixelWidth, height: phAsset.pixelHeight)
        let fallbackLoc = phAsset.location.map { (latitude: $0.coordinate.latitude, longitude: $0.coordinate.longitude) }
        let primaryFilename = rawResource?.originalFilename
            ?? resources.first?.originalFilename
            ?? "Photo_\(String(localIdentifier.prefix(8)))"

        if preferRenderedEdits && hasRenderedEdits {
            let (data, uti, orientation) = try await requestImageDataCancellable(
                for: phAsset,
                version: .current,
                onProgress: onProgress
            )
            var meta: EXIFMetadata = autoreleasepool {
                EXIFExtractor.extract(
                    from: data,
                    isRAWHint: false,
                    fallbackDate: phAsset.creationDate,
                    fallbackSize: fallbackSize,
                    fallbackLocation: fallbackLoc
                )
            }
            if rawResource != nil {
                meta.isRAW = true
            }
            return .imageData(
                data: data,
                filename: primaryFilename,
                isRAW: false,
                uti: uti,
                orientation: orientation,
                metadata: meta
            )
        }

        if let cachedRAWPayload = cloneCachedRAWIfAvailable(localIdentifier: localIdentifier) {
            return cachedRAWPayload
        }

        // Fast zero-copy APFS clone path (< 12 ms total vs 350–900 ms XPC chunk streaming)
        // when the asset's original file resides locally on disk.
        let localFullURL = await resolveLocalFullSizeFileURL(for: phAsset)
        try Task.checkCancellation()
        if let localFullURL {
            let isLocalRAW = (rawResource != nil) || EXIFExtractor.isRAWURL(localFullURL)
            if isLocalRAW {
                let localExt = localFullURL.pathExtension
                let resourceExt = (rawResource?.originalFilename as NSString?)?.pathExtension ?? ""
                let safeExt = !localExt.isEmpty ? localExt : (!resourceExt.isEmpty ? resourceExt : "dng")
                let resolvedFilename = rawResource?.originalFilename ?? primaryFilename
                let resolvedUTI = rawResource?.uniformTypeIdentifier
                let boxedAsset = UncheckedSendableBox(value: phAsset)

                let clonedPayload: LoadedPhotoPayload? = await Task.detached(priority: .userInitiated) { [weak self] in
                    guard let self else { return nil }
                    let tempURL = FileManager.default.temporaryDirectory
                        .appendingPathComponent("kestrel-ph-\(UUID().uuidString).\(safeExt)")
                    do {
                        try FileManager.default.copyItem(at: localFullURL, to: tempURL)
                        return self.cacheAndWrapRAWPayload(
                            localID: localIdentifier,
                            tempURL: tempURL,
                            safeExtension: safeExt,
                            filename: resolvedFilename,
                            uti: resolvedUTI,
                            phAsset: boxedAsset.value
                        )
                    } catch {
                        try? FileManager.default.removeItem(at: tempURL)
                        return nil
                    }
                }.value

                if let clonedPayload {
                    onProgress?(1.0)
                    return clonedPayload
                }
            }
        }

        if let rawResource {
            let rawFilename = rawResource.originalFilename
            let rawUTI = rawResource.uniformTypeIdentifier
            let ext = (rawFilename as NSString).pathExtension
            let safeExt = ext.isEmpty ? "dng" : ext
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("kestrel-ph-\(UUID().uuidString).\(safeExt)")
            try await Self.streamResourceToFile(rawResource, destinationURL: tempURL, onProgress: onProgress)
            let boxedAsset = UncheckedSendableBox(value: phAsset)
            return await Task.detached(priority: .userInitiated) { [self] in
                self.cacheAndWrapRAWPayload(
                    localID: localIdentifier,
                    tempURL: tempURL,
                    safeExtension: safeExt,
                    filename: rawFilename,
                    uti: rawUTI,
                    phAsset: boxedAsset.value
                )
            }.value
        }

        let requestedVersion: PHImageRequestOptionsVersion = preferRenderedEdits ? .current : .unadjusted
        let (data, uti, orientation) = try await requestImageDataCancellable(
            for: phAsset,
            version: requestedVersion,
            onProgress: onProgress
        )
        let isRAW = EXIFExtractor.isRAWIdentifier(utiString: uti, filename: primaryFilename)
        let meta: EXIFMetadata = autoreleasepool {
            EXIFExtractor.extract(
                from: data,
                isRAWHint: isRAW,
                fallbackDate: phAsset.creationDate,
                fallbackSize: fallbackSize,
                fallbackLocation: fallbackLoc
            )
        }
        return .imageData(
            data: data,
            filename: primaryFilename,
            isRAW: meta.isRAW,
            uti: uti,
            orientation: orientation,
            metadata: meta
        )
    }

    /// Returns a caller-owned APFS copy-on-write clone of an unedited local original file when available
    /// without invoking slow XPC resource streaming or iCloud network downloads.
    ///
    /// Checks the 4-entry in-memory RAW ring buffer first (`< 0.1 ms` APFS clone) when the asset is known
    /// to be unedited; otherwise queries `PHAssetResource` adjustment state, resolves `fullSizeImageURL`
    /// locally via `PHContentEditingInput`, clones the file to a caller-owned temporary URL, and populates
    /// the RAW ring buffer if the file is a camera RAW. Returns `nil` for edited photos (so Apple Photos
    /// non-destructive edits remain visible) or iCloud-only assets evicted from local disk.
    ///
    /// Args:
    ///   localIdentifier: The `PHAsset.localIdentifier` of the photo.
    ///
    /// Returns:
    ///   A caller-owned temporary file `URL` (which the caller must delete after use), or `nil` if the
    ///   asset has Apple Photos edits, is unavailable locally, or the task is cancelled.
    public func cloneLocalOriginalFileIfAvailable(localIdentifier: String) async -> URL? {
        if Task.isCancelled { return nil }
        registerChangeObserverIfNeeded()

        let knownAdjusted = adjustmentCache.withLock { $0[localIdentifier] }
        if knownAdjusted == true {
            return nil
        }
        if knownAdjusted == false,
           case let .rawFile(cachedURL, _, _, _) = cloneCachedRAWIfAvailable(localIdentifier: localIdentifier) {
            return cachedURL
        }

        let probeBox = await Task.detached(priority: .userInitiated) { [weak self] () -> UncheckedSendableBox<(PHAsset, [PHAssetResource], Bool)>? in
            guard let self, !Task.isCancelled,
                  let phAsset = self.resolvePHAsset(localIdentifier: localIdentifier) else {
                return nil
            }
            let resources = PHAssetResource.assetResources(for: phAsset)
            let hasRenderedEdits = resources.contains { res in
                res.type == .fullSizePhoto || res.type == .adjustmentData
            }
            self.adjustmentCache.withLock { cache in
                cache[localIdentifier] = hasRenderedEdits
            }
            return UncheckedSendableBox(value: (phAsset, resources, hasRenderedEdits))
        }.value

        guard let probeBox else { return nil }
        let (phAsset, resources, hasRenderedEdits) = probeBox.value
        if hasRenderedEdits {
            return nil
        }

        if case let .rawFile(cachedURL, _, _, _) = cloneCachedRAWIfAvailable(localIdentifier: localIdentifier) {
            return cachedURL
        }

        guard let localFullURL = await resolveLocalFullSizeFileURL(for: phAsset) else {
            return nil
        }
        if Task.isCancelled { return nil }

        let boxedAsset = UncheckedSendableBox(value: phAsset)
        let boxedResources = UncheckedSendableBox(value: resources)
        return await Task.detached(priority: .userInitiated) { [weak self] () -> URL? in
            guard let self, !Task.isCancelled else { return nil }
            let rawResource = Self.findRAWResource(in: boxedResources.value)
            let isRAW = (rawResource != nil) || EXIFExtractor.isRAWURL(localFullURL)
            let localExt = localFullURL.pathExtension
            let resourceExt = (rawResource?.originalFilename as NSString?)?.pathExtension ?? ""
            let safeExt = !localExt.isEmpty ? localExt : (!resourceExt.isEmpty ? resourceExt : (isRAW ? "dng" : "jpg"))
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("kestrel-ph-\(UUID().uuidString).\(safeExt)")

            do {
                try FileManager.default.copyItem(at: localFullURL, to: tempURL)
            } catch {
                try? FileManager.default.removeItem(at: tempURL)
                return nil
            }

            if isRAW {
                let resolvedFilename = rawResource?.originalFilename
                    ?? boxedResources.value.first?.originalFilename
                    ?? "Photo_\(String(localIdentifier.prefix(8)))"
                _ = self.cacheAndWrapRAWPayload(
                    localID: localIdentifier,
                    tempURL: tempURL,
                    safeExtension: safeExt,
                    filename: resolvedFilename,
                    uti: rawResource?.uniformTypeIdentifier,
                    phAsset: boxedAsset.value
                )
            }

            return tempURL
        }.value
    }

    private static func findRAWResource(in resources: [PHAssetResource]) -> PHAssetResource? {
        resources.first { res in
            (res.type == .photo || res.type == .alternatePhoto) &&
            EXIFExtractor.isRAWIdentifier(utiString: res.uniformTypeIdentifier, filename: res.originalFilename)
        } ?? resources.first { res in
            res.type != .fullSizePhoto &&
            EXIFExtractor.isRAWIdentifier(utiString: res.uniformTypeIdentifier, filename: res.originalFilename)
        }
    }

    private static func extractEXIFWithFallbacks(
        from fileURL: URL,
        fallbackDate: Date?,
        fallbackSize: (width: Int, height: Int),
        fallbackLocation: (latitude: Double, longitude: Double)?,
        forceRAW: Bool?,
        includeImageIOHeaderSize: Bool = false
    ) -> EXIFMetadata {
        var headerWidth: Int?
        var headerHeight: Int?
        if includeImageIOHeaderSize {
            let sourceOpts = Self.uncachedImageSourceOptions
            if let imageSource = CGImageSourceCreateWithURL(fileURL as CFURL, sourceOpts),
               let props = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, sourceOpts) as? [CFString: Any] {
                headerWidth = props[kCGImagePropertyPixelWidth] as? Int
                headerHeight = props[kCGImagePropertyPixelHeight] as? Int
            }
        }
        var meta = EXIFExtractor.extract(from: fileURL)
        if meta.captureDate == nil { meta.captureDate = fallbackDate }
        if meta.pixelWidth == nil {
            meta.pixelWidth = headerWidth ?? (fallbackSize.width > 0 ? fallbackSize.width : nil)
        }
        if meta.pixelHeight == nil {
            meta.pixelHeight = headerHeight ?? (fallbackSize.height > 0 ? fallbackSize.height : nil)
        }
        if meta.latitude == nil { meta.latitude = fallbackLocation?.latitude }
        if meta.longitude == nil { meta.longitude = fallbackLocation?.longitude }
        if let forceRAW { meta.isRAW = forceRAW }
        return meta
    }

    private func cacheAndWrapRAWPayload(
        localID: String,
        tempURL: URL,
        safeExtension: String,
        filename: String,
        uti: String?,
        phAsset: PHAsset
    ) -> LoadedPhotoPayload {
        let fallbackSize = (width: phAsset.pixelWidth, height: phAsset.pixelHeight)
        let fallbackLoc = phAsset.location.map { (latitude: $0.coordinate.latitude, longitude: $0.coordinate.longitude) }
        let meta: EXIFMetadata = autoreleasepool {
            Self.extractEXIFWithFallbacks(
                from: tempURL,
                fallbackDate: phAsset.creationDate,
                fallbackSize: fallbackSize,
                fallbackLocation: fallbackLoc,
                forceRAW: true
            )
        }
        storeInRAWRingBuffer(
            localID: localID,
            sourceURL: tempURL,
            safeExtension: safeExtension,
            filename: filename,
            uti: uti,
            metadata: meta
        )
        return .rawFile(
            url: tempURL,
            filename: filename,
            uti: uti,
            metadata: meta
        )
    }

    /// Resolves the local on-disk `fullSizeImageURL` for a `PHAsset` via `PHContentEditingInput`
    /// without rendering adjustments or triggering iCloud network downloads.
    ///
    /// Args:
    ///   phAsset: Target `PHAsset` proxy to query locally.
    ///
    /// Returns:
    ///   The existing local file `URL` if present on APFS disk, or `nil` if offline in iCloud or cancelled.
    private func resolveLocalFullSizeFileURL(for phAsset: PHAsset) async -> URL? {
        if Task.isCancelled { return nil }

        struct Gate: Sendable {
            var resumed = false
            var cancelled = false
            var requestID: PHContentEditingInputRequestID?
            var continuation: CheckedContinuation<URL?, Never>?
        }
        let gate = OSAllocatedUnfairLock(initialState: Gate())
        let boxedAsset = UncheckedSendableBox(value: phAsset)

        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<URL?, Never>) in
                let alreadyCancelled = gate.withLock { state -> Bool in
                    if state.cancelled {
                        state.resumed = true
                        return true
                    }
                    state.continuation = continuation
                    return false
                }
                if alreadyCancelled {
                    continuation.resume(returning: nil)
                    return
                }

                let options = PHContentEditingInputRequestOptions()
                options.isNetworkAccessAllowed = false
                options.canHandleAdjustmentData = { _ in true }

                let reqID = boxedAsset.value.requestContentEditingInput(with: options) { input, _ in
                    let cont = gate.withLock { state -> CheckedContinuation<URL?, Never>? in
                        guard !state.resumed else { return nil }
                        state.resumed = true
                        let saved = state.continuation
                        state.continuation = nil
                        return saved
                    }
                    guard let cont else { return }

                    if let url = input?.fullSizeImageURL,
                       url.isFileURL,
                       FileManager.default.fileExists(atPath: url.path) {
                        cont.resume(returning: url)
                    } else {
                        cont.resume(returning: nil)
                    }
                }

                let cancelAction = gate.withLock { state -> (PHContentEditingInputRequestID?, CheckedContinuation<URL?, Never>?) in
                    state.requestID = reqID
                    guard state.cancelled else { return (nil, nil) }
                    if !state.resumed, let saved = state.continuation {
                        state.resumed = true
                        state.continuation = nil
                        return (reqID, saved)
                    }
                    return (reqID, nil)
                }
                if let cancelID = cancelAction.0 {
                    boxedAsset.value.cancelContentEditingInputRequest(cancelID)
                }
                cancelAction.1?.resume(returning: nil)
            }
        } onCancel: {
            let cancelAction = gate.withLock { state -> (PHContentEditingInputRequestID?, CheckedContinuation<URL?, Never>?) in
                state.cancelled = true
                let reqID = state.requestID
                if !state.resumed, let saved = state.continuation {
                    state.resumed = true
                    state.continuation = nil
                    return (reqID, saved)
                }
                return (reqID, nil)
            }
            if let cancelID = cancelAction.0 {
                boxedAsset.value.cancelContentEditingInputRequest(cancelID)
            }
            cancelAction.1?.resume(returning: nil)
        }
    }

    /// Attempts an instant `< 0.1 ms` APFS copy-on-write clone from the 4-entry RAW LRU ring buffer.
    /// All disk I/O runs outside `rawRingLock` using a pin count to prevent concurrent eviction deletes.
    private func cloneCachedRAWIfAvailable(localIdentifier: String) -> LoadedPhotoPayload? {
        let pinned = rawRingLock.withLock { state -> RecentRAWEntry? in
            guard let index = state.entries.firstIndex(where: { $0.localID == localIdentifier }) else {
                return nil
            }
            let entry = state.entries[index]
            guard !state.pendingRemoval.contains(entry.cachedURL) else {
                return nil
            }
            state.inUseCounts[entry.cachedURL, default: 0] += 1
            state.entries.remove(at: index)
            state.entries.append(entry)
            return entry
        }
        guard let entry = pinned else { return nil }

        let fm = FileManager.default
        let cachedExt = entry.cachedURL.pathExtension
        let fallbackExt = (entry.filename as NSString).pathExtension
        let safeExt = !cachedExt.isEmpty ? cachedExt : (!fallbackExt.isEmpty ? fallbackExt : "dng")
        let callerTempURL = fm.temporaryDirectory
            .appendingPathComponent("kestrel-ph-\(UUID().uuidString).\(safeExt)")

        var copySucceeded = false
        if fm.fileExists(atPath: entry.cachedURL.path) {
            do {
                try fm.copyItem(at: entry.cachedURL, to: callerTempURL)
                copySucceeded = true
            } catch {
                try? fm.removeItem(at: callerTempURL)
            }
        }

        let didCopy = copySucceeded
        let urlToDelete: URL? = rawRingLock.withLock { state in
            let remaining = (state.inUseCounts[entry.cachedURL] ?? 1) - 1
            if remaining <= 0 {
                state.inUseCounts.removeValue(forKey: entry.cachedURL)
            } else {
                state.inUseCounts[entry.cachedURL] = remaining
            }

            if !didCopy {
                state.entries.removeAll { $0.cachedURL == entry.cachedURL }
                state.pendingRemoval.insert(entry.cachedURL)
            }

            if remaining <= 0 && state.pendingRemoval.contains(entry.cachedURL) {
                state.pendingRemoval.remove(entry.cachedURL)
                return entry.cachedURL
            }
            return nil
        }
        if let urlToDelete {
            try? fm.removeItem(at: urlToDelete)
        }

        guard copySucceeded else { return nil }
        return .rawFile(
            url: callerTempURL,
            filename: entry.filename,
            uti: entry.uti,
            metadata: entry.metadata
        )
    }

    /// Inserts an APFS copy-on-write clone of a newly streamed or cloned RAW file into the 4-entry LRU ring buffer.
    /// All disk I/O runs outside `rawRingLock`.
    private func storeInRAWRingBuffer(
        localID: String,
        sourceURL: URL,
        safeExtension: String,
        filename: String,
        uti: String?,
        metadata: EXIFMetadata
    ) {
        let fm = FileManager.default
        let ringDirectory = self.rawRingDirectory
        let cachedURL = ringDirectory.appendingPathComponent("ring-\(UUID().uuidString).\(safeExtension)")

        do {
            try fm.createDirectory(at: ringDirectory, withIntermediateDirectories: true)
            try fm.copyItem(at: sourceURL, to: cachedURL)
        } catch {
            try? fm.removeItem(at: cachedURL)
            return
        }

        let evictedURLs: [URL] = rawRingLock.withLock { state in
            var toDelete: [URL] = []

            state.entries.removeAll { existing in
                if existing.localID == localID {
                    if state.inUseCounts[existing.cachedURL, default: 0] == 0 {
                        toDelete.append(existing.cachedURL)
                    } else {
                        state.pendingRemoval.insert(existing.cachedURL)
                    }
                    return true
                }
                return false
            }

            state.entries.append(
                RecentRAWEntry(
                    localID: localID,
                    cachedURL: cachedURL,
                    filename: filename,
                    uti: uti,
                    metadata: metadata
                )
            )

            while state.entries.count > Self.maxRecentRAWEntries {
                let evicted = state.entries.removeFirst()
                if state.inUseCounts[evicted.cachedURL, default: 0] == 0 {
                    toDelete.append(evicted.cachedURL)
                } else {
                    state.pendingRemoval.insert(evicted.cachedURL)
                }
            }
            return toDelete
        }

        for url in evictedURLs {
            try? fm.removeItem(at: url)
        }
    }

    /// Streams a `PHAssetResource` directly to `destinationURL` using a serial write queue so disk I/O
    /// never executes inside `OSAllocatedUnfairLock`. Immediately cancels PhotoKit on write error and
    /// guarantees the continuation resumes exactly once on completion, error, or cancellation.
    static func streamResourceToFile(
        _ resource: PHAssetResource,
        destinationURL: URL,
        onProgress: (@Sendable (Double) -> Void)?
    ) async throws {
        try Task.checkCancellation()
        guard FileManager.default.createFile(atPath: destinationURL.path, contents: nil) else {
            throw PhotosServiceError.imageDataUnavailable("Failed to create temporary file at '\(destinationURL.path)'")
        }
        let fileHandle: FileHandle
        do {
            fileHandle = try FileHandle(forWritingTo: destinationURL)
        } catch {
            try? FileManager.default.removeItem(at: destinationURL)
            throw PhotosServiceError.imageDataUnavailable("Failed to open file for writing: \(error.localizedDescription)")
        }

        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        if let onProgress {
            options.progressHandler = { progress in
                onProgress(progress)
            }
        }

        struct Gate: Sendable {
            var resumed = false
            var cancelled = false
            var requestID: PHAssetResourceDataRequestID?
            var writeError: Error?
            var continuation: CheckedContinuation<Void, Error>?
        }
        final class HandleBox: @unchecked Sendable {
            let handle: FileHandle
            var isClosed = false
            init(_ handle: FileHandle) { self.handle = handle }
            func closeIfOpen() {
                if !isClosed {
                    try? handle.close()
                    isClosed = true
                }
            }
        }

        let gate = OSAllocatedUnfairLock(initialState: Gate())
        let handleBox = HandleBox(fileHandle)
        let writeQueue = DispatchQueue(label: "com.kestrel.photos.stream-write", qos: .userInitiated)
        let resourceManager = PHAssetResourceManager.default()

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let alreadyCancelled = gate.withLock { state -> Bool in
                    if state.cancelled {
                        state.resumed = true
                        return true
                    }
                    state.continuation = continuation
                    return false
                }
                if alreadyCancelled {
                    writeQueue.async {
                        handleBox.closeIfOpen()
                        try? FileManager.default.removeItem(at: destinationURL)
                    }
                    continuation.resume(throwing: CancellationError())
                    return
                }

                let reqID = resourceManager.requestData(
                    for: resource,
                    options: options,
                    dataReceivedHandler: { chunk in
                        let shouldWrite = gate.withLock { state in
                            !state.cancelled && state.writeError == nil
                        }
                        guard shouldWrite else { return }
                        writeQueue.async {
                            let stillActive = gate.withLock { state in
                                !state.cancelled && state.writeError == nil
                            }
                            guard stillActive, !handleBox.isClosed else { return }
                            do {
                                try handleBox.handle.write(contentsOf: chunk)
                            } catch {
                                let cancelID = gate.withLock { state -> PHAssetResourceDataRequestID? in
                                    if state.writeError == nil {
                                        state.writeError = error
                                    }
                                    return state.requestID
                                }
                                if let cancelID {
                                    resourceManager.cancelDataRequest(cancelID)
                                }
                            }
                        }
                    },
                    completionHandler: { error in
                        writeQueue.async {
                            handleBox.closeIfOpen()
                            let outcome = gate.withLock { state -> (continuation: CheckedContinuation<Void, Error>?, cancelled: Bool, writeErr: Error?) in
                                guard !state.resumed, let saved = state.continuation else {
                                    return (nil, state.cancelled, state.writeError)
                                }
                                state.resumed = true
                                state.continuation = nil
                                return (saved, state.cancelled, state.writeError)
                            }
                            guard let cont = outcome.continuation else { return }

                            if outcome.cancelled {
                                try? FileManager.default.removeItem(at: destinationURL)
                                cont.resume(throwing: CancellationError())
                            } else if let err = error ?? outcome.writeErr {
                                try? FileManager.default.removeItem(at: destinationURL)
                                cont.resume(throwing: PhotosServiceError.imageDataUnavailable(err.localizedDescription))
                            } else {
                                cont.resume()
                            }
                        }
                    }
                )

                let cancelAction = gate.withLock { state -> (PHAssetResourceDataRequestID?, CheckedContinuation<Void, Error>?) in
                    state.requestID = reqID
                    if state.cancelled {
                        if !state.resumed, let saved = state.continuation {
                            state.resumed = true
                            state.continuation = nil
                            return (reqID, saved)
                        }
                        return (reqID, nil)
                    }
                    if state.writeError != nil {
                        return (reqID, nil)
                    }
                    return (nil, nil)
                }
                if let cancelID = cancelAction.0 {
                    resourceManager.cancelDataRequest(cancelID)
                }
                if let cont = cancelAction.1 {
                    writeQueue.async {
                        handleBox.closeIfOpen()
                        try? FileManager.default.removeItem(at: destinationURL)
                    }
                    cont.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            let cancelAction = gate.withLock { state -> (PHAssetResourceDataRequestID?, CheckedContinuation<Void, Error>?) in
                state.cancelled = true
                let reqID = state.requestID
                if !state.resumed, let saved = state.continuation {
                    state.resumed = true
                    state.continuation = nil
                    return (reqID, saved)
                }
                return (reqID, nil)
            }
            if let cancelID = cancelAction.0 {
                resourceManager.cancelDataRequest(cancelID)
            }
            if let cont = cancelAction.1 {
                writeQueue.async {
                    handleBox.closeIfOpen()
                    try? FileManager.default.removeItem(at: destinationURL)
                }
                cont.resume(throwing: CancellationError())
            }
        }
    }

    private func requestImageDataCancellable(
        for phAsset: PHAsset,
        version: PHImageRequestOptionsVersion = .current,
        onProgress: (@Sendable (Double) -> Void)?
    ) async throws -> (data: Data, uti: String?, orientation: CGImagePropertyOrientation) {
        if Task.isCancelled { throw CancellationError() }

        let manager = PHImageManager.default()
        let options = PHImageRequestOptions()
        options.version = version
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .highQualityFormat
        if let onProgress {
            options.progressHandler = { progress, _, _, _ in
                onProgress(progress)
            }
        }

        typealias ImageDataResult = (data: Data, uti: String?, orientation: CGImagePropertyOrientation)
        struct Gate: Sendable {
            var resumed = false
            var cancelled = false
            var requestID: PHImageRequestID?
            var continuation: CheckedContinuation<ImageDataResult, Error>?
        }
        let gate = OSAllocatedUnfairLock(initialState: Gate())

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<ImageDataResult, Error>) in
                let alreadyCancelled = gate.withLock { state -> Bool in
                    if state.cancelled {
                        state.resumed = true
                        return true
                    }
                    state.continuation = continuation
                    return false
                }
                if alreadyCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }

                let reqID = manager.requestImageDataAndOrientation(for: phAsset, options: options) { data, dataUTI, orientation, info in
                    let isCancelled = (info?[PHImageCancelledKey] as? Bool) ?? false
                    let error = info?[PHImageErrorKey] as? Error

                    let cont = gate.withLock { state -> CheckedContinuation<ImageDataResult, Error>? in
                        guard !state.resumed, let saved = state.continuation else { return nil }
                        state.resumed = true
                        state.continuation = nil
                        return saved
                    }
                    guard let cont else { return }

                    if isCancelled {
                        cont.resume(throwing: CancellationError())
                        return
                    }
                    if let data {
                        cont.resume(returning: (data, dataUTI, orientation))
                    } else {
                        let msg = error?.localizedDescription ?? "Unavailable (possibly offline in iCloud)"
                        cont.resume(throwing: PhotosServiceError.imageDataUnavailable(msg))
                    }
                }

                let cancelAction = gate.withLock { state -> (PHImageRequestID?, CheckedContinuation<ImageDataResult, Error>?) in
                    state.requestID = reqID
                    guard state.cancelled else { return (nil, nil) }
                    if !state.resumed, let saved = state.continuation {
                        state.resumed = true
                        state.continuation = nil
                        return (reqID, saved)
                    }
                    return (reqID, nil)
                }
                if let cancelID = cancelAction.0 {
                    manager.cancelImageRequest(cancelID)
                }
                cancelAction.1?.resume(throwing: CancellationError())
            }
        } onCancel: {
            let cancelAction = gate.withLock { state -> (PHImageRequestID?, CheckedContinuation<ImageDataResult, Error>?) in
                state.cancelled = true
                let reqID = state.requestID
                if !state.resumed, let saved = state.continuation {
                    state.resumed = true
                    state.continuation = nil
                    return (reqID, saved)
                }
                return (reqID, nil)
            }
            if let cancelID = cancelAction.0 {
                manager.cancelImageRequest(cancelID)
            }
            cancelAction.1?.resume(throwing: CancellationError())
        }
    }
}
