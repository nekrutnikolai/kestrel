import CoreLocation
import Foundation
import KestrelCore
import Photos
import os

/// Sanctioned `PhotoKit` and disk implementation of `LibraryExportService` (Phases 1 & 5).
///
/// Enforces ADR-001 ("Stage & Ingest" + "Library Sidekick") and ADR-006 (non-destructive handling):
/// - Original camera RAW files are **never** mutated or moved in place.
/// - Local folder exports copy picked assets with collision-safe filenames, stream PhotoKit originals
///   via `PHAssetResourceManager`, write optional `.xmp` sidecars when `speciesLabel` is set, and
///   encode merged Focus Stack / Panorama masters with inherited EXIF/TIFF/GPS and IPTC keywords.
/// - Apple Photos exports create or reuse a named user album, add local picks via
///   `PHAssetCreationRequest`, link existing `PHAsset`s directly (avoiding duplicate iCloud uploads),
///   optionally sync `isFavorite = true`, and import encoded merged masters from temporary files that
///   are deleted immediately after `performChanges` completes.
public final class PhotoKitLibraryExportService: LibraryExportService, @unchecked Sendable {
    private struct UncheckedSendableBox<Value>: @unchecked Sendable {
        let value: Value
    }

    private actor AlbumSerializationLock {
        private struct Waiter {
            let id: UUID
            let continuation: CheckedContinuation<Bool, Never>
        }

        private var isHeld = false
        private var waiters: [Waiter] = []

        func acquire() async -> Bool {
            if Task.isCancelled { return false }
            if !isHeld {
                isHeld = true
                return true
            }
            let waiterID = UUID()
            return await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                    if Task.isCancelled {
                        continuation.resume(returning: false)
                        return
                    }
                    if !isHeld {
                        isHeld = true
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
                isHeld = false
            }
        }

        private func cancelWaiter(id: UUID) {
            if let index = waiters.firstIndex(where: { $0.id == id }) {
                let waiter = waiters.remove(at: index)
                waiter.continuation.resume(returning: false)
            }
        }
    }

    private static let staleExportTempAgeSeconds: TimeInterval = 3_600
    private static let defaultAlbumTitle = "Kestrel Masters"

    private let fileManager = FileManager.default
    private let albumLock = AlbumSerializationLock()

    /// Creates a lightweight PhotoKit / local-disk export service without triggering permission prompts,
    /// asynchronously sweeping stale `kestrel-photos-export-*` staging folders older than 1 hour.
    public init() {
        DispatchQueue.global(qos: .utility).async {
            Self.sweepStaleExportTempDirectories()
        }
    }

    private static func sweepStaleExportTempDirectories() {
        autoreleasepool {
            let fm = FileManager.default
            let cutoff = Date().addingTimeInterval(-staleExportTempAgeSeconds)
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

                for itemURL in items where itemURL.lastPathComponent.hasPrefix("kestrel-photos-export-") {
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

    private static func mapPhotoKitError(_ error: Error) -> Error {
        if error is CancellationError {
            return CancellationError()
        }
        let nsError = error as NSError
        // Code 3072 (`PHPhotosError.userCancelled`) or `NSUserCancelledError` means the user cancelled.
        if nsError.code == 3072 || (nsError.domain == NSCocoaErrorDomain && nsError.code == NSUserCancelledError) {
            return CancellationError()
        }
        return LibraryExportError.photoKitOperationFailed(error.localizedDescription)
    }

    /// Exports picked assets and merged masters to Apple Photos or a local directory.
    ///
    /// Follows Apple's Human Interface Guidelines (https://developer.apple.com/design/human-interface-guidelines)
    /// by reporting monotonic progress and returning concrete identifiers for every created merged master
    /// (`PHAsset.localIdentifier` for Apple Photos albums or file paths for local folder exports).
    ///
    /// Args:
    ///   request: Batch export specification including picks, merged masters, destination, and format.
    ///   onProgress: `@Sendable` callback receiving monotonic completion progress in `[0.0, 1.0]`.
    ///
    /// Returns:
    ///   An `ExportResult` summarizing exported asset counts, master counts, synced favorites,
    ///   destination summary, and created master identifiers.
    ///
    /// Throws:
    ///   `LibraryExportError` for authorization, IO, encoding, or PhotoKit failures, or `CancellationError` if cancelled.
    public func export(
        _ request: ExportRequest,
        onProgress: @Sendable (Double) -> Void
    ) async throws -> ExportResult {
        try Task.checkCancellation()

        switch request.destination {
        case let .localDirectory(directoryURL):
            return try await exportToLocalDirectory(
                request,
                directoryURL: directoryURL,
                onProgress: onProgress
            )
        case let .applePhotosAlbum(albumTitle):
            return try await exportToApplePhotosAlbum(
                request,
                albumTitle: albumTitle,
                onProgress: onProgress
            )
        }
    }

    /// Updates the `isFavorite` flag on an existing Apple Photos asset via `PHPhotoLibrary.performChanges`.
    ///
    /// Args:
    ///   localIdentifier: The `PHAsset.localIdentifier` to update.
    ///   isFavorite: Desired favorite state (`true` to favorite, `false` to unfavorite).
    ///
    /// Throws:
    ///   `LibraryExportError.unauthorized` if read/write Photos access is not granted,
    ///   `LibraryExportError.assetNotFound` if the asset does not exist,
    ///   `LibraryExportError.photoKitOperationFailed` if PhotoKit rejects the change,
    ///   or `CancellationError` if cancelled.
    public func setApplePhotosFavorite(localIdentifier: String, isFavorite: Bool) async throws {
        try Task.checkCancellation()
        try await ensurePhotoLibraryAuthorized()

        let hasAsset = await Task.detached(priority: .userInitiated) {
            PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil).firstObject != nil
        }.value
        guard hasAsset else {
            throw LibraryExportError.assetNotFound(localIdentifier)
        }

        let foundLock = OSAllocatedUnfairLock(initialState: false)
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let fetched = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil)
                guard let phAsset = fetched.firstObject else { return }
                foundLock.withLock { $0 = true }
                let changeRequest = PHAssetChangeRequest(for: phAsset)
                changeRequest.isFavorite = isFavorite
            }
        } catch {
            throw Self.mapPhotoKitError(error)
        }

        let didFind = foundLock.withLock { $0 }
        guard didFind else {
            throw LibraryExportError.assetNotFound(localIdentifier)
        }
    }

    /// Reversibly deletes photo assets via Apple Photos' Recently Deleted album or macOS Finder Trash.
    ///
    /// Follows Apple's Human Interface Guidelines (https://developer.apple.com/design/human-interface-guidelines)
    /// for destructive actions by ensuring every deletion is recoverable and mediated by sanctioned OS APIs:
    /// - `.photoLibrary` assets are deleted in a single batched `PHPhotoLibrary.shared().performChanges`
    ///   transaction using `PHAssetChangeRequest.deleteAssets`, triggering macOS's native confirmation sheet
    ///   and moving photos into Apple Photos' **Recently Deleted** album (never touching private SQLite).
    /// - `.localFile` assets (and any companion `.xmp` sidecars alongside them) are moved reversibly to
    ///   macOS Finder Trash via `FileManager.trashItem(at:resultingItemURL:)`—never `removeItem`.
    ///
    /// Args:
    ///   assets: The `PhotoAsset` items requested for deletion.
    ///
    /// Returns:
    ///   The total count of Apple Photos assets and local image files moved to Recently Deleted or Trash.
    ///
    /// Throws:
    ///   `LibraryExportError.unauthorized` if Apple Photos read/write access is required and not granted,
    ///   `LibraryExportError.photoKitOperationFailed` if PhotoKit rejects or the user cancels deletion,
    ///   `LibraryExportError.fileTrashFailed` if Finder Trash rejects moving a local file,
    ///   or `CancellationError` if cancelled.
    public func deleteAssets(_ assets: [PhotoAsset]) async throws -> Int {
        guard !assets.isEmpty else { return 0 }
        try Task.checkCancellation()

        var photoIDs: [String] = []
        var seenPhotoIDs = Set<String>()
        var localFileURLs: [URL] = []

        for asset in assets {
            switch asset.origin {
            case let .photoLibrary(localID):
                if seenPhotoIDs.insert(localID).inserted {
                    photoIDs.append(localID)
                }
            case let .localFile(fileURL):
                localFileURLs.append(fileURL)
            }
        }

        var deletedCount = 0

        if !photoIDs.isEmpty {
            try await ensurePhotoLibraryAuthorized()
            let precheckCount = await Task.detached(priority: .userInitiated) {
                PHAsset.fetchAssets(withLocalIdentifiers: photoIDs, options: nil).count
            }.value
            if precheckCount > 0 {
                let deletedPhotoCountLock = OSAllocatedUnfairLock(initialState: 0)
                do {
                    try await PHPhotoLibrary.shared().performChanges {
                        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: photoIDs, options: nil)
                        guard fetched.count > 0 else { return }
                        PHAssetChangeRequest.deleteAssets(fetched)
                        deletedPhotoCountLock.withLock { $0 = fetched.count }
                    }
                } catch {
                    throw Self.mapPhotoKitError(error)
                }
                deletedCount += deletedPhotoCountLock.withLock { $0 }
            }
        }

        if !localFileURLs.isEmpty {
            for fileURL in localFileURLs {
                try Task.checkCancellation()
                guard fileManager.fileExists(atPath: fileURL.path) else { continue }
                do {
                    try fileManager.trashItem(at: fileURL, resultingItemURL: nil)
                } catch {
                    throw LibraryExportError.fileTrashFailed(fileURL, underlying: error.localizedDescription)
                }
                deletedCount += 1

                let sidecarURL = fileURL.deletingPathExtension().appendingPathExtension("xmp")
                if sidecarURL != fileURL, fileManager.fileExists(atPath: sidecarURL.path) {
                    do {
                        try fileManager.trashItem(at: sidecarURL, resultingItemURL: nil)
                    } catch {
                        throw LibraryExportError.fileTrashFailed(sidecarURL, underlying: error.localizedDescription)
                    }
                }
            }
        }

        return deletedCount
    }

    // MARK: - Local Directory Export

    private func exportToLocalDirectory(
        _ request: ExportRequest,
        directoryURL: URL,
        onProgress: @Sendable (Double) -> Void
    ) async throws -> ExportResult {
        do {
            try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        } catch {
            throw LibraryExportError.destinationCreationFailed(directoryURL, underlying: error.localizedDescription)
        }

        let totalUnits = max(request.pickedAssets.count + request.mergedMasters.count, 1)
        var completedUnits = 0
        var exportedAssetCount = 0
        var exportedMasterCount = 0
        var createdMasterPaths: [String] = []
        createdMasterPaths.reserveCapacity(request.mergedMasters.count)

        if request.pickedAssets.isEmpty && request.mergedMasters.isEmpty {
            onProgress(1.0)
            return ExportResult(
                exportedAssetCount: 0,
                exportedMasterCount: 0,
                syncedFavoriteCount: 0,
                destinationSummary: directoryURL.path,
                createdMasterIdentifiers: []
            )
        }

        for asset in request.pickedAssets {
            try Task.checkCancellation()

            let exportedFileURL: URL
            switch asset.origin {
            case let .localFile(sourceURL):
                guard fileManager.fileExists(atPath: sourceURL.path) else {
                    throw LibraryExportError.assetNotFound(sourceURL.path)
                }
                let destinationURL = collisionSafeURL(
                    in: directoryURL,
                    preferredFilename: sourceURL.lastPathComponent
                )
                do {
                    try fileManager.copyItem(at: sourceURL, to: destinationURL)
                } catch {
                    throw LibraryExportError.fileCopyFailed(
                        source: sourceURL,
                        destination: destinationURL,
                        underlying: error.localizedDescription
                    )
                }
                exportedFileURL = destinationURL

            case let .photoLibrary(localIdentifier):
                exportedFileURL = try await exportPhotoLibraryResource(
                    localIdentifier: localIdentifier,
                    fallbackFilename: asset.filename,
                    into: directoryURL
                )
            }

            if let speciesLabel = asset.speciesLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
               !speciesLabel.isEmpty {
                let keywords = XMPSidecarWriter.normalizedKeywords(speciesLabel: speciesLabel)
                let sidecarBase = exportedFileURL.deletingPathExtension().lastPathComponent
                let sidecarURL = collisionSafeURL(in: directoryURL, preferredFilename: "\(sidecarBase).xmp")
                try XMPSidecarWriter.write(
                    to: sidecarURL,
                    keywords: keywords,
                    caption: speciesLabel,
                    title: exportedFileURL.deletingPathExtension().lastPathComponent
                )
            }

            exportedAssetCount += 1
            completedUnits += 1
            onProgress(Double(completedUnits) / Double(totalUnits))
        }

        for master in request.mergedMasters {
            try Task.checkCancellation()

            let preferredBase = sanitizedFilenameStem(master.title, fallback: "Kestrel_Master")
            let preferredExt = MasterImageEncoder.fileExtension(for: request.masterFormat)
            let stagingURL = directoryURL.appendingPathComponent(".kestrel-staging-\(UUID().uuidString).\(preferredExt)")

            let encoded = try MasterImageEncoder.encode(master, format: request.masterFormat, destinationURL: stagingURL)
            let finalExt = encoded.url.pathExtension.isEmpty ? preferredExt : encoded.url.pathExtension
            let finalURL = collisionSafeURL(
                in: directoryURL,
                preferredFilename: "\(preferredBase).\(finalExt)"
            )
            do {
                try fileManager.moveItem(at: encoded.url, to: finalURL)
            } catch {
                try? fileManager.removeItem(at: encoded.url)
                throw LibraryExportError.fileCopyFailed(
                    source: encoded.url,
                    destination: finalURL,
                    underlying: error.localizedDescription
                )
            }

            createdMasterPaths.append(finalURL.path)
            exportedMasterCount += 1
            completedUnits += 1
            onProgress(Double(completedUnits) / Double(totalUnits))
        }

        onProgress(1.0)
        return ExportResult(
            exportedAssetCount: exportedAssetCount,
            exportedMasterCount: exportedMasterCount,
            syncedFavoriteCount: 0,
            destinationSummary: directoryURL.path,
            createdMasterIdentifiers: createdMasterPaths
        )
    }

    // MARK: - Apple Photos Album Export

    private struct PreparedLocalPick: Sendable {
        let fileURL: URL
        let originalFilename: String
        let captureDate: Date?
        let latitude: Double?
        let longitude: Double?
    }

    private struct PreparedMasterUpload: Sendable {
        let encodedFileURL: URL
        let originalFilename: String
        let captureDate: Date?
        let latitude: Double?
        let longitude: Double?
    }

    private func exportToApplePhotosAlbum(
        _ request: ExportRequest,
        albumTitle: String,
        onProgress: @Sendable (Double) -> Void
    ) async throws -> ExportResult {
        try await ensurePhotoLibraryAuthorized()

        let normalizedAlbumTitle = albumTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveAlbumTitle = normalizedAlbumTitle.isEmpty ? Self.defaultAlbumTitle : normalizedAlbumTitle

        let localPicks = try prepareLocalPicks(from: request.pickedAssets)
        var seenExistingPhotoIDs = Set<String>()
        var existingPhotoIDs: [String] = []
        for asset in request.pickedAssets {
            if case let .photoLibrary(localID) = asset.origin,
               seenExistingPhotoIDs.insert(localID).inserted {
                existingPhotoIDs.append(localID)
            }
        }

        let tempDirectory = fileManager.temporaryDirectory
            .appendingPathComponent("kestrel-photos-export-\(UUID().uuidString)", isDirectory: true)
        var createdTempDirectory = false
        defer {
            if createdTempDirectory {
                try? fileManager.removeItem(at: tempDirectory)
            }
        }

        // Progress budget: 0.0–0.6 for encoding merged masters, 0.6–1.0 for PhotoKit transaction.
        let masterCount = request.mergedMasters.count
        var preparedMasters: [PreparedMasterUpload] = []
        preparedMasters.reserveCapacity(masterCount)

        if masterCount > 0 {
            do {
                try fileManager.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
                createdTempDirectory = true
            } catch {
                throw LibraryExportError.destinationCreationFailed(tempDirectory, underlying: error.localizedDescription)
            }

            let ext = MasterImageEncoder.fileExtension(for: request.masterFormat)
            for (index, master) in request.mergedMasters.enumerated() {
                try Task.checkCancellation()
                let stem = sanitizedFilenameStem(master.title, fallback: "Kestrel_Master_\(index + 1)")
                let tempURL = collisionSafeURL(in: tempDirectory, preferredFilename: "\(stem).\(ext)")
                let encoded = try MasterImageEncoder.encode(master, format: request.masterFormat, destinationURL: tempURL)
                preparedMasters.append(
                    PreparedMasterUpload(
                        encodedFileURL: encoded.url,
                        originalFilename: encoded.url.lastPathComponent,
                        captureDate: master.referenceAsset?.metadata.captureDate,
                        latitude: master.referenceAsset?.metadata.latitude,
                        longitude: master.referenceAsset?.metadata.longitude
                    )
                )
                let fraction = 0.6 * (Double(index + 1) / Double(masterCount))
                onProgress(fraction)
            }
        } else {
            onProgress(0.25)
        }

        try Task.checkCancellation()

        let syncFavorites = request.syncFavoritesToExistingPhotos

        struct TransactionCounts: Sendable {
            var addedAssets = 0
            var addedMasters = 0
            var syncedFavorites = 0
            var missingPlaceholders = 0
        }
        let countsLock = OSAllocatedUnfairLock(initialState: TransactionCounts())
        let createdMasterIDsLock = OSAllocatedUnfairLock(initialState: [String]())

        // Serialize album lookup + creation so concurrent auto-saves never create duplicate albums.
        guard await albumLock.acquire() else {
            throw CancellationError()
        }
        do {
            try Task.checkCancellation()
            let existingCollectionID = await Task.detached(priority: .userInitiated) { [weak self] in
                self?.findUserAlbumIdentifier(titled: effectiveAlbumTitle)
            }.value
            try Task.checkCancellation()

            try await PHPhotoLibrary.shared().performChanges {
                    let albumChangeRequest: PHAssetCollectionChangeRequest?
                    if let existingCollectionID,
                       let existingCollection = PHAssetCollection.fetchAssetCollections(
                           withLocalIdentifiers: [existingCollectionID],
                           options: nil
                       ).firstObject {
                        albumChangeRequest = PHAssetCollectionChangeRequest(for: existingCollection)
                    } else {
                        albumChangeRequest = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(
                            withTitle: effectiveAlbumTitle
                        )
                    }

                    var itemsToAddToAlbum: [Any] = []
                    var addedAssetCount = 0
                    var addedMasterCount = 0
                    var syncedFavoriteCount = 0
                    var missingPlaceholderCount = 0
                    var createdMasterIDs: [String] = []
                    createdMasterIDs.reserveCapacity(preparedMasters.count)

                    // 1. Add local-file picks as new assets without moving/mutating originals.
                    for pick in localPicks {
                        let creationRequest = PHAssetCreationRequest.forAsset()
                        let options = PHAssetResourceCreationOptions()
                        options.originalFilename = pick.originalFilename
                        options.shouldMoveFile = false
                        creationRequest.addResource(with: .photo, fileURL: pick.fileURL, options: options)
                        if let captureDate = pick.captureDate {
                            creationRequest.creationDate = captureDate
                        }
                        if let lat = pick.latitude, let lon = pick.longitude, lat.isFinite, lon.isFinite {
                            creationRequest.location = CLLocation(latitude: lat, longitude: lon)
                        }
                        guard let placeholder = creationRequest.placeholderForCreatedAsset else {
                            missingPlaceholderCount += 1
                            continue
                        }
                        itemsToAddToAlbum.append(placeholder)
                        addedAssetCount += 1
                    }

                    // 2. Link existing Apple Photos assets directly into the album (no iCloud duplication).
                    if !existingPhotoIDs.isEmpty {
                        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: existingPhotoIDs, options: nil)
                        var assetsByID: [String: PHAsset] = [:]
                        assetsByID.reserveCapacity(fetched.count)
                        fetched.enumerateObjects { phAsset, _, _ in
                            assetsByID[phAsset.localIdentifier] = phAsset
                        }

                        for localID in existingPhotoIDs {
                            guard let phAsset = assetsByID[localID] else { continue }
                            itemsToAddToAlbum.append(phAsset)
                            addedAssetCount += 1
                            if syncFavorites {
                                let assetChange = PHAssetChangeRequest(for: phAsset)
                                assetChange.isFavorite = true
                                syncedFavoriteCount += 1
                            }
                        }
                    }

                    // 3. Import pre-encoded merged masters with embedded EXIF/IPTC/GPS metadata.
                    for master in preparedMasters {
                        let creationRequest = PHAssetCreationRequest.forAsset()
                        let options = PHAssetResourceCreationOptions()
                        options.originalFilename = master.originalFilename
                        options.shouldMoveFile = false
                        creationRequest.addResource(with: .photo, fileURL: master.encodedFileURL, options: options)
                        if let captureDate = master.captureDate {
                            creationRequest.creationDate = captureDate
                        }
                        if let lat = master.latitude, let lon = master.longitude, lat.isFinite, lon.isFinite {
                            creationRequest.location = CLLocation(latitude: lat, longitude: lon)
                        }
                        guard let placeholder = creationRequest.placeholderForCreatedAsset else {
                            missingPlaceholderCount += 1
                            continue
                        }
                        itemsToAddToAlbum.append(placeholder)
                        createdMasterIDs.append(placeholder.localIdentifier)
                        addedMasterCount += 1
                    }

                    if !itemsToAddToAlbum.isEmpty {
                        albumChangeRequest?.addAssets(itemsToAddToAlbum as NSArray)
                    }

                    let finalCounts = TransactionCounts(
                        addedAssets: addedAssetCount,
                        addedMasters: addedMasterCount,
                        syncedFavorites: syncedFavoriteCount,
                        missingPlaceholders: missingPlaceholderCount
                    )
                    countsLock.withLock { state in
                        state = finalCounts
                    }
                    let capturedMasterIDs = createdMasterIDs
                    createdMasterIDsLock.withLock { state in
                        state = capturedMasterIDs
                    }
            }
            await albumLock.release()
        } catch {
            await albumLock.release()
            throw Self.mapPhotoKitError(error)
        }

        let counts = countsLock.withLock { $0 }
        if counts.missingPlaceholders > 0 {
            throw LibraryExportError.photoKitOperationFailed(
                "PhotoKit did not return a placeholder for \(counts.missingPlaceholders) exported item(s)."
            )
        }

        onProgress(1.0)
        let createdIDs = createdMasterIDsLock.withLock { $0 }
        return ExportResult(
            exportedAssetCount: counts.addedAssets,
            exportedMasterCount: counts.addedMasters,
            syncedFavoriteCount: counts.syncedFavorites,
            destinationSummary: "Apple Photos Album: \(effectiveAlbumTitle)",
            createdMasterIdentifiers: createdIDs
        )
    }

    // MARK: - Helpers

    private func ensurePhotoLibraryAuthorized() async throws {
        var status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status == .notDetermined {
            status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        }
        guard status == .authorized || status == .limited else {
            throw LibraryExportError.unauthorized(currentStatusDescription: describeAuthorizationStatus(status))
        }
    }

    private func describeAuthorizationStatus(_ status: PHAuthorizationStatus) -> String {
        switch status {
        case .notDetermined: return "notDetermined"
        case .restricted: return "restricted"
        case .denied: return "denied"
        case .authorized: return "authorized"
        case .limited: return "limited"
        @unknown default: return "unknown"
        }
    }

    private func prepareLocalPicks(from assets: [PhotoAsset]) throws -> [PreparedLocalPick] {
        var picks: [PreparedLocalPick] = []
        for asset in assets {
            guard case let .localFile(url) = asset.origin else { continue }
            guard fileManager.fileExists(atPath: url.path) else {
                throw LibraryExportError.assetNotFound(url.path)
            }
            let filename = url.lastPathComponent.isEmpty ? asset.filename : url.lastPathComponent
            picks.append(
                PreparedLocalPick(
                    fileURL: url,
                    originalFilename: filename,
                    captureDate: asset.metadata.captureDate,
                    latitude: asset.metadata.latitude,
                    longitude: asset.metadata.longitude
                )
            )
        }
        return picks
    }

    private func findUserAlbumIdentifier(titled title: String) -> String? {
        let collections = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: nil)
        var matchID: String?
        collections.enumerateObjects { collection, _, stop in
            if collection.localizedTitle == title {
                matchID = collection.localIdentifier
                stop.pointee = true
            }
        }
        return matchID
    }

    private func exportPhotoLibraryResource(
        localIdentifier: String,
        fallbackFilename: String,
        into directoryURL: URL
    ) async throws -> URL {
        try Task.checkCancellation()
        try await ensurePhotoLibraryAuthorized()

        let resourceBox = try await Task.detached(priority: .userInitiated) { () -> UncheckedSendableBox<PHAssetResource> in
            let fetched = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil)
            guard let phAsset = fetched.firstObject else {
                throw LibraryExportError.assetNotFound(localIdentifier)
            }

            let resources = PHAssetResource.assetResources(for: phAsset)
            // Respect rendered Apple Photos edits (`.fullSizePhoto`) before falling back to RAW / original `.photo`.
            let preferredResource = resources.first { $0.type == .fullSizePhoto }
                ?? resources.first { res in
                    EXIFExtractor.isRAWIdentifier(utiString: res.uniformTypeIdentifier, filename: res.originalFilename)
                }
                ?? resources.first { $0.type == .photo }
                ?? resources.first

            guard let resource = preferredResource else {
                throw LibraryExportError.assetNotFound("No exportable resource for \(localIdentifier)")
            }
            return UncheckedSendableBox(value: resource)
        }.value

        let resource = resourceBox.value
        let candidateName = resource.originalFilename.isEmpty ? fallbackFilename : resource.originalFilename
        let destinationURL = collisionSafeURL(in: directoryURL, preferredFilename: candidateName)

        do {
            try await PhotosLibraryService.streamResourceToFile(
                resource,
                destinationURL: destinationURL,
                onProgress: nil
            )
        } catch {
            try? fileManager.removeItem(at: destinationURL)
            throw Self.mapPhotoKitError(error)
        }

        return destinationURL
    }

    private func collisionSafeURL(in directoryURL: URL, preferredFilename: String) -> URL {
        let candidate = directoryURL.appendingPathComponent(preferredFilename)
        guard fileManager.fileExists(atPath: candidate.path) else {
            return candidate
        }

        let ext = candidate.pathExtension
        let stem = candidate.deletingPathExtension().lastPathComponent
        var suffix = 1
        while true {
            let numberedName = ext.isEmpty ? "\(stem)_\(suffix)" : "\(stem)_\(suffix).\(ext)"
            let numberedURL = directoryURL.appendingPathComponent(numberedName)
            if !fileManager.fileExists(atPath: numberedURL.path) {
                return numberedURL
            }
            suffix += 1
        }
    }

    private func sanitizedFilenameStem(_ rawTitle: String, fallback: String) -> String {
        let disallowed = CharacterSet(charactersIn: "/\\:?%*|\"<>")
        let cleaned = rawTitle
            .components(separatedBy: disallowed)
            .joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? fallback : cleaned
    }
}
