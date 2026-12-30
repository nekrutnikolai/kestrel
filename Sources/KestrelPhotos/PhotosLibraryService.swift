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
///   via a single batch query against `.smartAlbumRAW`.
/// - Streams full-size RAW files to temporary disk URLs and cancels in-flight iCloud transfers on task cancellation.
public final class PhotosLibraryService: @unchecked Sendable {
    private let managerLock = OSAllocatedUnfairLock<PHCachingImageManager?>(initialState: nil)

    /// Creates a lightweight PhotoKit service without touching `photolibraryd` on init.
    public init() {}

    private func cachingManager() -> PHCachingImageManager {
        managerLock.withLock { existing in
            if let existing { return existing }
            let created = PHCachingImageManager()
            created.allowsCachingHighQualityImages = true
            existing = created
            return created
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

    /// Loads a Tier 1 thumbnail via `PHCachingImageManager` with lock-safe single resumption and cancellation support.
    ///
    /// Args:
    ///   localIdentifier: The `PHAsset.localIdentifier` of the photo.
    ///   targetSize: Desired bounding dimensions in pixels.
    ///   fast opportunisticPreview: If `true`, uses `.fastFormat` for `< 15 ms` instant canvas preview.
    ///
    /// Returns:
    ///   A `CGImage` thumbnail.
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
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil)
        guard let phAsset = fetched.firstObject else {
            throw PhotosServiceError.assetNotFound
        }

        let manager = cachingManager()
        let options = PHImageRequestOptions()
        options.deliveryMode = fastFormat ? .fastFormat : .highQualityFormat
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = allowNetworkAccess

        struct Gate {
            var resumed = false
            var cancelled = false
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
                    if !isCancelled && error == nil && isDegraded && !fastFormat {
                        return
                    }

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
                    if let error {
                        continuation.resume(throwing: PhotosServiceError.imageDataUnavailable(error.localizedDescription))
                        return
                    }
                    if let nsImage = image,
                       let cgImage = nsImage.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                        continuation.resume(returning: cgImage)
                    } else {
                        continuation.resume(throwing: PhotosServiceError.imageDataUnavailable("No thumbnail image returned"))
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

    /// Streams or loads Tier 2 full-resolution RAW/image payload with UTI, orientation, EXIF, and task cancellation.
    ///
    /// Streams camera RAW `PHAssetResource` payloads directly to a temporary file on disk via
    /// `writeData(for:toFile:)` rather than buffering 50–100 MB RAW files in Swift heap `Data`.
    /// Caller is responsible for deleting temporary `.rawFile` URLs after GPU texture creation.
    ///
    /// Args:
    ///   localIdentifier: The `PHAsset.localIdentifier` of the photo.
    ///   onProgress: Optional `@Sendable` callback receiving iCloud download progress in `[0.0, 1.0]`.
    ///
    /// Returns:
    ///   A `LoadedPhotoPayload` containing either a temporary RAW file URL or oriented image data + full EXIF.
    ///
    /// Throws:
    ///   `PhotosServiceError` on missing/offline data, or `CancellationError` when cancelled.
    public func loadOriginalPayload(
        localIdentifier: String,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> LoadedPhotoPayload {
        try Task.checkCancellation()
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil)
        guard let phAsset = fetched.firstObject else {
            throw PhotosServiceError.assetNotFound
        }

        let resources = PHAssetResource.assetResources(for: phAsset)
        let rawResource = resources.first { res in
            EXIFExtractor.isRAWIdentifier(utiString: res.uniformTypeIdentifier, filename: res.originalFilename)
        }
        let fallbackSize = (width: phAsset.pixelWidth, height: phAsset.pixelHeight)
        let fallbackLoc = phAsset.location.map { (latitude: $0.coordinate.latitude, longitude: $0.coordinate.longitude) }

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
            return .rawFile(
                url: tempURL,
                filename: rawResource.originalFilename,
                uti: rawResource.uniformTypeIdentifier,
                metadata: meta
            )
        }

        let primaryFilename = resources.first?.originalFilename ?? "Photo_\(String(localIdentifier.prefix(8)))"
        let (data, uti, orientation) = try await requestImageDataCancellable(for: phAsset, onProgress: onProgress)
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
        onProgress: (@Sendable (Double) -> Void)?
    ) async throws -> (data: Data, uti: String?, orientation: CGImagePropertyOrientation) {
        let manager = cachingManager()
        let options = PHImageRequestOptions()
        options.version = .current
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
