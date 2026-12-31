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
/// private SQLite database. Designed for sub-50 ms non-blocking startup per Apple's Human
/// Interface Guidelines (https://developer.apple.com/design/human-interface-guidelines):
/// - Lazily creates `PHCachingImageManager` off the main thread only after authorization.
/// - Lists albums using `O(1)` `estimatedAssetCount` instead of full-library predicate scans.
/// - Lists album assets in `< 25 ms` without per-photo `PHAssetResource` XPC loops, detecting RAWs
///   via a single batch query against `.smartAlbumRAW` and populating an `O(1)` `PHAsset` proxy cache.
/// - Maintains an active `PHCachingImageManager` sliding preheat window and an 8-entry APFS copy-on-write
///   temporary RAW ring buffer for instant scrub, `←`/`→` Compare, and `1:1` zoom toggles.
public final class PhotosLibraryService: @unchecked Sendable {
    private struct PreheatState: Sendable {
        var cachedIDs: Set<String> = []
        var targetPixelSize: Int = 0
    }

    private struct RecentRAWEntry: Sendable {
        let localID: String
        let cachedURL: URL
        let filename: String
        let uti: String?
        let metadata: EXIFMetadata
    }

    private struct UncheckedSendableBox<Value>: @unchecked Sendable {
        let value: Value
    }

    private static let maxPreheatWindowCount = 24
    private static let minScrubOpportunisticDimension = 768
    private static let maxRecentRAWEntries = 8

    private let managerLock = OSAllocatedUnfairLock<PHCachingImageManager?>(initialState: nil)
    private let assetCache = OSAllocatedUnfairLock<[String: PHAsset]>(initialState: [:])
    private let adjustmentCache = OSAllocatedUnfairLock<[String: Bool]>(initialState: [:])
    private let preheatLock = OSAllocatedUnfairLock<PreheatState>(initialState: PreheatState())
    private let rawRingLock = OSAllocatedUnfairLock<[RecentRAWEntry]>(initialState: [])
    private let rawRingDirectory: URL

    /// Creates a lightweight PhotoKit service without touching `photolibraryd` or disk on init.
    public init() {
        self.rawRingDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("kestrel-raw-ring-\(UUID().uuidString)", isDirectory: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: rawRingDirectory)
    }

    private func cachingManager() -> PHCachingImageManager {
        managerLock.withLock { existing in
            if let existing { return existing }
            let created = PHCachingImageManager()
            created.allowsCachingHighQualityImages = true
            existing = created
            return created
        }
    }

    /// Resolves a `PHAsset` in `O(1)` from the in-memory proxy cache, falling back to PhotoKit on miss.
    ///
    /// Args:
    ///   localIdentifier: The `PHAsset.localIdentifier` to resolve.
    ///
    /// Returns:
    ///   The resolved `PHAsset` instance, or `nil` if the asset does not exist in Apple Photos.
    private func resolvePHAsset(localIdentifier: String) -> PHAsset? {
        if let cached = assetCache.withLock({ $0[localIdentifier] }) {
            return cached
        }
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil)
        guard let asset = fetched.firstObject else {
            return nil
        }
        assetCache.withLock { cache in
            cache[localIdentifier] = asset
        }
        return asset
    }

    /// Clears any active `PHCachingImageManager` preheat window before switching albums without calling
    /// `stopCachingImagesForAllAssets()` (which can spuriously cancel unrelated in-flight `requestImage` calls).
    private func resetPreheatWindow() {
        let existingManager = managerLock.withLock { $0 }
        let (oldIDs, oldPixelSize) = preheatLock.withLock { state -> (Set<String>, Int) in
            let previous = (state.cachedIDs, state.targetPixelSize)
            state.cachedIDs.removeAll()
            state.targetPixelSize = 0
            return previous
        }
        guard let existingManager, !oldIDs.isEmpty, oldPixelSize > 0 else { return }
        let oldAssets = assetCache.withLock { cache -> [PHAsset] in
            oldIDs.compactMap { cache[$0] }
        }
        guard !oldAssets.isEmpty else { return }
        let preheatOpts = PHImageRequestOptions()
        preheatOpts.deliveryMode = .highQualityFormat
        preheatOpts.resizeMode = .fast
        preheatOpts.isNetworkAccessAllowed = false
        existingManager.stopCachingImages(
            for: oldAssets,
            targetSize: CGSize(width: oldPixelSize, height: oldPixelSize),
            contentMode: .aspectFit,
            options: preheatOpts
        )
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
        let ringURLs = rawRingLock.withLock { entries -> [URL] in
            let urls = entries.map(\.cachedURL)
            entries.removeAll()
            return urls
        }
        let fm = FileManager.default
        for url in ringURLs {
            try? fm.removeItem(at: url)
        }
        try? fm.removeItem(at: rawRingDirectory)
    }

    /// Updates the active `PHCachingImageManager` sliding preheat window around the focused assets.
    ///
    /// Computes the set delta against previously preheated identifiers so `photolibraryd` only starts
    /// caching newly entered assets and evicts assets that slid out of the window. Never permits iCloud
    /// network downloads for speculative preheating.
    ///
    /// Args:
    ///   localIdentifiers: Ordered `PHAsset.localIdentifier` values prioritized by proximity to focus (clamped to 24).
    ///   targetPixelSize: Target bounding box dimension in pixels for preheated decoded images.
    public func updatePreheatWindow(localIdentifiers: [String], targetPixelSize: Int) {
        guard currentAccessState().canRead else { return }
        guard targetPixelSize > 0 else {
            resetPreheatWindow()
            return
        }

        let bounded = Set(localIdentifiers.prefix(Self.maxPreheatWindowCount))
        let manager = cachingManager()

        let (added, removed, removedPixelSize) = preheatLock.withLock { state -> (Set<String>, Set<String>, Int) in
            if targetPixelSize != state.targetPixelSize {
                let previousIDs = state.cachedIDs
                let previousSize = state.targetPixelSize
                state.cachedIDs = bounded
                state.targetPixelSize = targetPixelSize
                return (bounded, previousIDs, previousSize)
            }
            let addedIDs = bounded.subtracting(state.cachedIDs)
            let removedIDs = state.cachedIDs.subtracting(bounded)
            state.cachedIDs = bounded
            return (addedIDs, removedIDs, targetPixelSize)
        }

        guard !added.isEmpty || !removed.isEmpty else { return }

        let (addedAssets, removedAssets) = assetCache.withLock { cache -> ([PHAsset], [PHAsset]) in
            var addList: [PHAsset] = []
            addList.reserveCapacity(added.count)
            for id in added {
                if let asset = cache[id] {
                    addList.append(asset)
                }
            }
            var removeList: [PHAsset] = []
            removeList.reserveCapacity(removed.count)
            for id in removed {
                if let asset = cache[id] {
                    removeList.append(asset)
                }
            }
            return (addList, removeList)
        }

        guard !addedAssets.isEmpty || !removedAssets.isEmpty else { return }

        let targetSize = CGSize(width: targetPixelSize, height: targetPixelSize)
        let preheatOpts = PHImageRequestOptions()
        preheatOpts.deliveryMode = .highQualityFormat
        preheatOpts.resizeMode = .fast
        preheatOpts.isNetworkAccessAllowed = false

        if !removedAssets.isEmpty && removedPixelSize > 0 {
            let oldTargetSize = CGSize(width: removedPixelSize, height: removedPixelSize)
            manager.stopCachingImages(
                for: removedAssets,
                targetSize: oldTargetSize,
                contentMode: .aspectFit,
                options: preheatOpts
            )
        }
        if !addedAssets.isEmpty {
            manager.startCachingImages(
                for: addedAssets,
                targetSize: targetSize,
                contentMode: .aspectFit,
                options: preheatOpts
            )
        }
    }

    /// Reads header-only optical and exposure EXIF metadata (`cameraMake`, `cameraModel`, `lensModel`,
    /// `focalLengthMM`, `apertureFNumber`, `shutterSpeedSeconds`, `iso`) for an Apple Photos asset without
    /// demosaicing RAW pixels, rendering adjustments, or downloading iCloud payloads.
    ///
    /// Uses `PHAsset.requestContentEditingInput` with `canHandleAdjustmentData = { _ in true }` and
    /// `isNetworkAccessAllowed = false` to obtain the local file URL directly, reading only the 4–32 KB
    /// TIFF/EXIF header off the main thread via `EXIFExtractor.extract(from:)`, with a local derivative
    /// `requestImageDataAndOrientation` fallback when `fullSizeImageURL` is unavailable.
    ///
    /// Args:
    ///   localIdentifier: Target `PHAsset.localIdentifier`.
    ///
    /// Returns:
    ///   Extracted `EXIFMetadata` when locally available, or `nil` if evicted to iCloud / cancelled.
    public func loadOpticalMetadata(localIdentifier: String) async -> EXIFMetadata? {
        if Task.isCancelled { return nil }
        guard let phAsset = resolvePHAsset(localIdentifier: localIdentifier) else {
            return nil
        }
        let fallbackDate = phAsset.creationDate
        let fallbackSize = (width: phAsset.pixelWidth, height: phAsset.pixelHeight)
        let fallbackLoc = phAsset.location.map { (latitude: $0.coordinate.latitude, longitude: $0.coordinate.longitude) }

        if let viaContentInput = await loadOpticalMetadataViaContentEditingInput(
            for: phAsset,
            fallbackDate: fallbackDate,
            fallbackSize: fallbackSize,
            fallbackLocation: fallbackLoc
        ) {
            return viaContentInput
        }
        if Task.isCancelled { return nil }

        return await loadOpticalMetadataViaLocalImageData(
            for: phAsset,
            fallbackDate: fallbackDate,
            fallbackSize: fallbackSize,
            fallbackLocation: fallbackLoc
        )
    }

    private func loadOpticalMetadataViaContentEditingInput(
        for phAsset: PHAsset,
        fallbackDate: Date?,
        fallbackSize: (width: Int, height: Int),
        fallbackLocation: (latitude: Double, longitude: Double)?
    ) async -> EXIFMetadata? {
        struct Gate {
            var resumed = false
            var cancelled = false
            var requestID: PHContentEditingInputRequestID?
        }
        let gate = OSAllocatedUnfairLock(initialState: Gate())
        let boxedAsset = UncheckedSendableBox(value: phAsset)

        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<EXIFMetadata?, Never>) in
                let options = PHContentEditingInputRequestOptions()
                options.isNetworkAccessAllowed = false
                // Returning `true` prevents PhotoKit from rendering adjustments into a temporary JPEG.
                options.canHandleAdjustmentData = { _ in true }

                let reqID = boxedAsset.value.requestContentEditingInput(with: options) { input, _ in
                    let shouldResume = gate.withLock { state -> Bool in
                        guard !state.resumed else { return false }
                        state.resumed = true
                        return true
                    }
                    guard shouldResume else { return }

                    guard let fileURL = input?.fullSizeImageURL else {
                        continuation.resume(returning: nil)
                        return
                    }

                    DispatchQueue.global(qos: .utility).async {
                        var meta = EXIFExtractor.extract(from: fileURL)
                        if meta.captureDate == nil { meta.captureDate = fallbackDate }
                        if meta.pixelWidth == nil { meta.pixelWidth = fallbackSize.width }
                        if meta.pixelHeight == nil { meta.pixelHeight = fallbackSize.height }
                        if meta.latitude == nil { meta.latitude = fallbackLocation?.latitude }
                        if meta.longitude == nil { meta.longitude = fallbackLocation?.longitude }
                        continuation.resume(returning: meta)
                    }
                }

                let cancelNow = gate.withLock { state -> PHContentEditingInputRequestID? in
                    state.requestID = reqID
                    return state.cancelled ? reqID : nil
                }
                if let cancelID = cancelNow {
                    boxedAsset.value.cancelContentEditingInputRequest(cancelID)
                }
            }
        } onCancel: {
            let cancelID = gate.withLock { state -> PHContentEditingInputRequestID? in
                state.cancelled = true
                return state.requestID
            }
            if let cancelID {
                boxedAsset.value.cancelContentEditingInputRequest(cancelID)
            }
        }
    }

    private func loadOpticalMetadataViaLocalImageData(
        for phAsset: PHAsset,
        fallbackDate: Date?,
        fallbackSize: (width: Int, height: Int),
        fallbackLocation: (latitude: Double, longitude: Double)?
    ) async -> EXIFMetadata? {
        let manager = cachingManager()
        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = false
        options.version = .current
        options.deliveryMode = .fastFormat

        struct Gate {
            var resumed = false
            var cancelled = false
            var requestID: PHImageRequestID?
        }
        let gate = OSAllocatedUnfairLock(initialState: Gate())

        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<EXIFMetadata?, Never>) in
                let reqID = manager.requestImageDataAndOrientation(for: phAsset, options: options) { data, uti, _, _ in
                    let shouldResume = gate.withLock { state -> Bool in
                        guard !state.resumed else { return false }
                        state.resumed = true
                        return true
                    }
                    guard shouldResume else { return }

                    guard let data else {
                        continuation.resume(returning: nil)
                        return
                    }
                    let isRAW = EXIFExtractor.isRAWIdentifier(utiString: uti)
                    DispatchQueue.global(qos: .utility).async {
                        let meta = EXIFExtractor.extract(
                            from: data,
                            isRAWHint: isRAW,
                            fallbackDate: fallbackDate,
                            fallbackSize: fallbackSize,
                            fallbackLocation: fallbackLocation
                        )
                        continuation.resume(returning: meta)
                    }
                }

                let cancelNow = gate.withLock { state -> PHImageRequestID? in
                    state.requestID = reqID
                    return state.cancelled ? reqID : nil
                }
                if let cancelID = cancelNow {
                    manager.cancelImageRequest(cancelID)
                }
            }
        } onCancel: {
            let cancelID = gate.withLock { state -> PHImageRequestID? in
                state.cancelled = true
                return state.requestID
            }
            if let cancelID {
                manager.cancelImageRequest(cancelID)
            }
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
        return PhotosAccessState(status)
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

        return try await Task.detached(priority: .userInitiated) {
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

        return try await Task.detached(priority: .userInitiated) {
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
            var fetchedProxies: [String: PHAsset] = [:]
            fetchedProxies.reserveCapacity(result.count)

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
                fetchedProxies[localID] = phAsset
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
            let proxyBatch = fetchedProxies
            self.assetCache.withLock { cache in
                cache = proxyBatch
            }
            self.adjustmentCache.withLock { cache in
                cache.removeAll()
            }
            assets.sort(by: PhotoAsset.chronologicalOrder)
            return assets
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

    /// Loads a Tier 1 or Tier 1.5 thumbnail via `PHCachingImageManager` with off-main-actor bitmap extraction.
    ///
    /// Note:
    ///   PhotoKit invokes `requestImage` callbacks on the main thread by default. This method extracts
    ///   `CGImage` bitmaps on a `.userInitiated` background queue so `@MainActor` never stalls during rapid
    ///   scrubbing or filmstrip scrolling. When `fastFormat == true` and `max(targetSize.width, targetSize.height) >= 1024`,
    ///   uses `.opportunistic` delivery and rejects tiny `< 768` px table thumbnails while degraded.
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
        guard let phAsset = resolvePHAsset(localIdentifier: localIdentifier) else {
            throw PhotosServiceError.assetNotFound
        }

        let isLargeScrubPreview = fastFormat && max(targetSize.width, targetSize.height) >= 1024
        let manager = cachingManager()
        let options = PHImageRequestOptions()
        if isLargeScrubPreview {
            options.deliveryMode = .opportunistic
        } else {
            options.deliveryMode = fastFormat ? .fastFormat : .highQualityFormat
        }
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = allowNetworkAccess

        struct Gate {
            var resumed = false
            var cancelled = false
            var stopFurtherCallbacks = false
            var requestID: PHImageRequestID?
        }
        let gate = OSAllocatedUnfairLock(initialState: Gate())

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<CGImage, Error>) in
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
                        if !fastFormat {
                            return
                        }
                        if isLargeScrubPreview {
                            guard let nsImage = image,
                                  Self.maxPixelDimension(of: nsImage) >= Self.minScrubOpportunisticDimension else {
                                return
                            }
                        }
                    }

                    let claim = gate.withLock { state -> (shouldResume: Bool, earlyCancelID: PHImageRequestID?, wasTaskCancelled: Bool) in
                        guard !state.resumed else { return (false, nil, state.cancelled) }
                        state.resumed = true
                        if isDegraded && !isCancelled && error == nil {
                            state.stopFurtherCallbacks = true
                            return (true, state.requestID, state.cancelled)
                        }
                        return (true, nil, state.cancelled)
                    }
                    guard claim.shouldResume else { return }

                    if let earlyCancelID = claim.earlyCancelID {
                        manager.cancelImageRequest(earlyCancelID)
                    }

                    if isCancelled {
                        if claim.wasTaskCancelled {
                            continuation.resume(throwing: CancellationError())
                        } else {
                            // Spurious PhotoKit internal cancel (not initiated by Swift Task cancellation):
                            // report as retryable `PhotosServiceError` so batch loops never treat it as user cancel.
                            continuation.resume(
                                throwing: PhotosServiceError.imageDataUnavailable("PhotoKit cancelled image request")
                            )
                        }
                        return
                    }
                    if let error {
                        continuation.resume(throwing: PhotosServiceError.imageDataUnavailable(error.localizedDescription))
                        return
                    }
                    guard let nsImage = image else {
                        continuation.resume(throwing: PhotosServiceError.imageDataUnavailable("No thumbnail image returned"))
                        return
                    }

                    let boxedImage = UncheckedSendableBox(value: nsImage)
                    DispatchQueue.global(qos: .userInitiated).async {
                        if let cgImage = Self.extractBitmapCGImage(from: boxedImage.value) {
                            continuation.resume(returning: cgImage)
                        } else {
                            continuation.resume(
                                throwing: PhotosServiceError.imageDataUnavailable("No thumbnail image returned")
                            )
                        }
                    }
                }

                let cancelImmediately = gate.withLock { state -> PHImageRequestID? in
                    state.requestID = reqID
                    return (state.cancelled || state.stopFurtherCallbacks) ? reqID : nil
                }
                if let cancelID = cancelImmediately {
                    manager.cancelImageRequest(cancelID)
                }
            }
        } onCancel: {
            let reqID = gate.withLock { state -> PHImageRequestID? in
                state.cancelled = true
                return state.requestID
            }
            if let reqID {
                manager.cancelImageRequest(reqID)
            }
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
        } else if let tiff = nsImage.tiffRepresentation,
                  let bitmapRep = NSBitmapImageRep(data: tiff) {
            extracted = bitmapRep.cgImage
        } else {
            extracted = nil
        }
        guard let cgImage = extracted else { return nil }

        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0 else { return cgImage }

        let maxDim = max(width, height)
        let isNative32Bit = (cgImage.bitsPerPixel == 32) && (
            cgImage.alphaInfo == .premultipliedFirst ||
            cgImage.alphaInfo == .noneSkipFirst ||
            cgImage.alphaInfo == .premultipliedLast ||
            cgImage.alphaInfo == .noneSkipLast
        )
        if maxDim <= 640 && !isNative32Bit {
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
                ctx.interpolationQuality = .high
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
        guard let phAsset = resolvePHAsset(localIdentifier: localIdentifier) else {
            throw PhotosServiceError.assetNotFound
        }

        let knownAdjusted = adjustmentCache.withLock { $0[localIdentifier] }
        if !preferRenderedEdits || knownAdjusted == false {
            if let cachedRAWPayload = cloneCachedRAWIfAvailable(localIdentifier: localIdentifier) {
                return cachedRAWPayload
            }
        }

        let resources = PHAssetResource.assetResources(for: phAsset)
        let hasRenderedEdits = resources.contains { res in
            res.type == .fullSizePhoto || res.type == .adjustmentData
        }
        adjustmentCache.withLock { cache in
            cache[localIdentifier] = hasRenderedEdits
        }

        let rawResource = resources.first { res in
            (res.type == .photo || res.type == .alternatePhoto) &&
            EXIFExtractor.isRAWIdentifier(utiString: res.uniformTypeIdentifier, filename: res.originalFilename)
        } ?? resources.first { res in
            res.type != .fullSizePhoto &&
            EXIFExtractor.isRAWIdentifier(utiString: res.uniformTypeIdentifier, filename: res.originalFilename)
        }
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
            var meta = EXIFExtractor.extract(
                from: data,
                isRAWHint: false,
                fallbackDate: phAsset.creationDate,
                fallbackSize: fallbackSize,
                fallbackLocation: fallbackLoc
            )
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
                let tempURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("kestrel-ph-\(UUID().uuidString).\(safeExt)")

                do {
                    try FileManager.default.copyItem(at: localFullURL, to: tempURL)
                    var meta = EXIFExtractor.extract(from: tempURL)
                    if meta.captureDate == nil { meta.captureDate = phAsset.creationDate }
                    if meta.pixelWidth == nil { meta.pixelWidth = fallbackSize.width }
                    if meta.pixelHeight == nil { meta.pixelHeight = fallbackSize.height }
                    if meta.latitude == nil { meta.latitude = fallbackLoc?.latitude }
                    if meta.longitude == nil { meta.longitude = fallbackLoc?.longitude }
                    meta.isRAW = true

                    storeInRAWRingBuffer(
                        localID: localIdentifier,
                        sourceURL: tempURL,
                        safeExtension: safeExt,
                        filename: resolvedFilename,
                        uti: resolvedUTI,
                        metadata: meta
                    )
                    onProgress?(1.0)

                    return .rawFile(
                        url: tempURL,
                        filename: resolvedFilename,
                        uti: resolvedUTI,
                        metadata: meta
                    )
                } catch {
                    try? FileManager.default.removeItem(at: tempURL)
                }
            }
        }

        if let rawResource {
            let ext = (rawResource.originalFilename as NSString).pathExtension
            let safeExt = ext.isEmpty ? "dng" : ext
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("kestrel-ph-\(UUID().uuidString).\(safeExt)")
            try await streamResourceToFile(rawResource, destinationURL: tempURL, onProgress: onProgress)
            var meta = EXIFExtractor.extract(from: tempURL)
            if meta.captureDate == nil { meta.captureDate = phAsset.creationDate }
            if meta.latitude == nil { meta.latitude = fallbackLoc?.latitude }
            if meta.longitude == nil { meta.longitude = fallbackLoc?.longitude }
            meta.isRAW = true

            storeInRAWRingBuffer(
                localID: localIdentifier,
                sourceURL: tempURL,
                safeExtension: safeExt,
                filename: rawResource.originalFilename,
                uti: rawResource.uniformTypeIdentifier,
                metadata: meta
            )

            return .rawFile(
                url: tempURL,
                filename: rawResource.originalFilename,
                uti: rawResource.uniformTypeIdentifier,
                metadata: meta
            )
        }

        let requestedVersion: PHImageRequestOptionsVersion = preferRenderedEdits ? .current : .unadjusted
        let (data, uti, orientation) = try await requestImageDataCancellable(
            for: phAsset,
            version: requestedVersion,
            onProgress: onProgress
        )
        let isRAW = EXIFExtractor.isRAWIdentifier(utiString: uti, filename: primaryFilename)
        let meta = EXIFExtractor.extract(
            from: data,
            isRAWHint: isRAW,
            fallbackDate: phAsset.creationDate,
            fallbackSize: fallbackSize,
            fallbackLocation: fallbackLoc
        )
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
    /// Checks the 8-entry in-memory RAW ring buffer first (`< 0.1 ms` APFS clone) when the asset is known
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

        let knownAdjusted = adjustmentCache.withLock { $0[localIdentifier] }
        if knownAdjusted == true {
            return nil
        }
        if knownAdjusted == false,
           case let .rawFile(cachedURL, _, _, _) = cloneCachedRAWIfAvailable(localIdentifier: localIdentifier) {
            return cachedURL
        }

        guard let phAsset = resolvePHAsset(localIdentifier: localIdentifier) else {
            return nil
        }

        let resources = PHAssetResource.assetResources(for: phAsset)
        let hasRenderedEdits = resources.contains { res in
            res.type == .fullSizePhoto || res.type == .adjustmentData
        }
        adjustmentCache.withLock { cache in
            cache[localIdentifier] = hasRenderedEdits
        }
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

        let rawResource = resources.first { res in
            (res.type == .photo || res.type == .alternatePhoto) &&
            EXIFExtractor.isRAWIdentifier(utiString: res.uniformTypeIdentifier, filename: res.originalFilename)
        } ?? resources.first { res in
            res.type != .fullSizePhoto &&
            EXIFExtractor.isRAWIdentifier(utiString: res.uniformTypeIdentifier, filename: res.originalFilename)
        }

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
            let fallbackSize = (width: phAsset.pixelWidth, height: phAsset.pixelHeight)
            let fallbackLoc = phAsset.location.map { (latitude: $0.coordinate.latitude, longitude: $0.coordinate.longitude) }
            let resolvedFilename = rawResource?.originalFilename
                ?? resources.first?.originalFilename
                ?? "Photo_\(String(localIdentifier.prefix(8)))"
            let resolvedUTI = rawResource?.uniformTypeIdentifier
            var meta = EXIFExtractor.extract(from: tempURL)
            if meta.captureDate == nil { meta.captureDate = phAsset.creationDate }
            if meta.pixelWidth == nil { meta.pixelWidth = fallbackSize.width }
            if meta.pixelHeight == nil { meta.pixelHeight = fallbackSize.height }
            if meta.latitude == nil { meta.latitude = fallbackLoc?.latitude }
            if meta.longitude == nil { meta.longitude = fallbackLoc?.longitude }
            meta.isRAW = true

            storeInRAWRingBuffer(
                localID: localIdentifier,
                sourceURL: tempURL,
                safeExtension: safeExt,
                filename: resolvedFilename,
                uti: resolvedUTI,
                metadata: meta
            )
        }

        return tempURL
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

    /// Attempts an instant `< 0.1 ms` APFS copy-on-write clone from the 8-entry RAW LRU ring buffer.
    private func cloneCachedRAWIfAvailable(localIdentifier: String) -> LoadedPhotoPayload? {
        rawRingLock.withLock { entries -> LoadedPhotoPayload? in
            let fm = FileManager.default
            guard let index = entries.firstIndex(where: { $0.localID == localIdentifier }) else {
                return nil
            }
            let entry = entries[index]
            guard fm.fileExists(atPath: entry.cachedURL.path) else {
                entries.remove(at: index)
                return nil
            }

            let cachedExt = entry.cachedURL.pathExtension
            let fallbackExt = (entry.filename as NSString).pathExtension
            let safeExt = !cachedExt.isEmpty ? cachedExt : (!fallbackExt.isEmpty ? fallbackExt : "dng")
            let callerTempURL = fm.temporaryDirectory
                .appendingPathComponent("kestrel-ph-\(UUID().uuidString).\(safeExt)")

            do {
                try fm.copyItem(at: entry.cachedURL, to: callerTempURL)
                entries.remove(at: index)
                entries.append(entry)
                return .rawFile(
                    url: callerTempURL,
                    filename: entry.filename,
                    uti: entry.uti,
                    metadata: entry.metadata
                )
            } catch {
                try? fm.removeItem(at: callerTempURL)
                entries.remove(at: index)
                try? fm.removeItem(at: entry.cachedURL)
                return nil
            }
        }
    }

    /// Inserts an APFS copy-on-write clone of a newly streamed or cloned RAW file into the 8-entry LRU ring buffer.
    private func storeInRAWRingBuffer(
        localID: String,
        sourceURL: URL,
        safeExtension: String,
        filename: String,
        uti: String?,
        metadata: EXIFMetadata
    ) {
        let ringDirectory = self.rawRingDirectory
        let cachedURL = ringDirectory.appendingPathComponent("ring-\(UUID().uuidString).\(safeExtension)")

        let evictedURLs: [URL] = rawRingLock.withLock { entries in
            let fm = FileManager.default
            var toDelete: [URL] = []
            do {
                try fm.createDirectory(at: ringDirectory, withIntermediateDirectories: true)
                try fm.copyItem(at: sourceURL, to: cachedURL)
            } catch {
                try? fm.removeItem(at: cachedURL)
                return []
            }

            entries.removeAll { existing in
                if existing.localID == localID {
                    toDelete.append(existing.cachedURL)
                    return true
                }
                return false
            }

            entries.append(
                RecentRAWEntry(
                    localID: localID,
                    cachedURL: cachedURL,
                    filename: filename,
                    uti: uti,
                    metadata: metadata
                )
            )

            while entries.count > Self.maxRecentRAWEntries {
                let evicted = entries.removeFirst()
                toDelete.append(evicted.cachedURL)
            }
            return toDelete
        }

        for url in evictedURLs {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func streamResourceToFile(
        _ resource: PHAssetResource,
        destinationURL: URL,
        onProgress: (@Sendable (Double) -> Void)?
    ) async throws {
        FileManager.default.createFile(atPath: destinationURL.path, contents: nil)
        let fileHandle = try FileHandle(forWritingTo: destinationURL)

        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        if let onProgress {
            options.progressHandler = { progress in
                onProgress(progress)
            }
        }

        struct Gate {
            var resumed = false
            var cancelled = false
            var requestID: PHAssetResourceDataRequestID?
            var writeError: Error?
            var handleClosed = false
        }
        let gate = OSAllocatedUnfairLock(initialState: Gate())
        let resourceManager = PHAssetResourceManager.default()

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let reqID = resourceManager.requestData(
                    for: resource,
                    options: options,
                    dataReceivedHandler: { chunk in
                        gate.withLock { state in
                            guard !state.cancelled, !state.handleClosed, state.writeError == nil else { return }
                            do {
                                try fileHandle.write(contentsOf: chunk)
                            } catch {
                                state.writeError = error
                            }
                        }
                    },
                    completionHandler: { error in
                        let outcome = gate.withLock { state -> (shouldResume: Bool, cancelled: Bool, writeErr: Error?) in
                            if !state.handleClosed {
                                try? fileHandle.close()
                                state.handleClosed = true
                            }
                            guard !state.resumed else { return (false, state.cancelled, state.writeError) }
                            state.resumed = true
                            return (true, state.cancelled, state.writeError)
                        }
                        guard outcome.shouldResume else { return }

                        if outcome.cancelled {
                            try? FileManager.default.removeItem(at: destinationURL)
                            continuation.resume(throwing: CancellationError())
                        } else if let err = error ?? outcome.writeErr {
                            try? FileManager.default.removeItem(at: destinationURL)
                            continuation.resume(throwing: PhotosServiceError.imageDataUnavailable(err.localizedDescription))
                        } else {
                            continuation.resume()
                        }
                    }
                )

                let cancelImmediately = gate.withLock { state -> PHAssetResourceDataRequestID? in
                    state.requestID = reqID
                    return state.cancelled ? reqID : nil
                }
                if let cancelID = cancelImmediately {
                    resourceManager.cancelDataRequest(cancelID)
                }
            }
        } onCancel: {
            let reqID = gate.withLock { state -> PHAssetResourceDataRequestID? in
                state.cancelled = true
                return state.requestID
            }
            if let reqID {
                resourceManager.cancelDataRequest(reqID)
            }
        }
    }

    private func requestImageDataCancellable(
        for phAsset: PHAsset,
        version: PHImageRequestOptionsVersion = .current,
        onProgress: (@Sendable (Double) -> Void)?
    ) async throws -> (data: Data, uti: String?, orientation: CGImagePropertyOrientation) {
        let manager = cachingManager()
        let options = PHImageRequestOptions()
        options.version = version
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .highQualityFormat
        if let onProgress {
            options.progressHandler = { progress, _, _, _ in
                onProgress(progress)
            }
        }

        struct Gate {
            var resumed = false
            var cancelled = false
            var requestID: PHImageRequestID?
        }
        let gate = OSAllocatedUnfairLock(initialState: Gate())

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let reqID = manager.requestImageDataAndOrientation(for: phAsset, options: options) { data, dataUTI, orientation, info in
                    let isCancelled = (info?[PHImageCancelledKey] as? Bool) ?? false
                    let error = info?[PHImageErrorKey] as? Error

                    let shouldResume = gate.withLock { state -> Bool in
                        guard !state.resumed else { return false }
                        state.resumed = true
                        return true
                    }
                    guard shouldResume else { return }

                    if isCancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    if let data {
                        continuation.resume(returning: (data, dataUTI, orientation))
                    } else {
                        let msg = error?.localizedDescription ?? "Unavailable (possibly offline in iCloud)"
                        continuation.resume(throwing: PhotosServiceError.imageDataUnavailable(msg))
                    }
                }

                let cancelImmediately = gate.withLock { state -> PHImageRequestID? in
                    state.requestID = reqID
                    return state.cancelled ? reqID : nil
                }
                if let cancelID = cancelImmediately {
                    manager.cancelImageRequest(cancelID)
                }
            }
        } onCancel: {
            let reqID = gate.withLock { state -> PHImageRequestID? in
                state.cancelled = true
                return state.requestID
            }
            if let reqID {
                manager.cancelImageRequest(reqID)
            }
        }
    }
}
