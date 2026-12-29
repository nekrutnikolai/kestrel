import AppKit
import CoreGraphics
import Foundation
import KestrelCore
import Photos

/// Represents a Photos Library album (Smart Album like Recents / RAW / Favorites, or a user album).
public struct PhotosAlbum: Identifiable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let estimatedCount: Int
    public let isSmartAlbum: Bool
    public let systemImage: String

    public init(id: String, title: String, estimatedCount: Int, isSmartAlbum: Bool, systemImage: String) {
        self.id = id
        self.title = title
        self.estimatedCount = estimatedCount
        self.isSmartAlbum = isSmartAlbum
        self.systemImage = systemImage
    }
}

public enum PhotosAccessState: Equatable, Sendable {
    case notDetermined
    case authorized
    case limited
    case denied
    case restricted

    public var canRead: Bool {
        self == .authorized || self == .limited
    }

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

public enum PhotosServiceError: Error, LocalizedError {
    case unauthorized
    case assetNotFound
    case imageDataUnavailable(String)

    public var errorDescription: String? {
        switch self {
        case .unauthorized: return "Apple Photos library access has not been granted."
        case .assetNotFound: return "Photo asset could not be found in Apple Photos."
        case let .imageDataUnavailable(msg): return "Unable to load image data from Apple Photos: \(msg)"
        }
    }
}

/// Sanctioned `PhotoKit` bridge for Apple Photos Library browsing and RAW loading.
///
/// Implements ADR-001 ("Stage & Ingest" + "Library Sidekick") without accessing
/// Apple Photos' private SQLite database directly. Follows Apple Human Interface
/// Guidelines privacy permission patterns
/// (https://developer.apple.com/design/human-interface-guidelines).
public final class PhotosLibraryService: @unchecked Sendable {
    private let imageManager = PHCachingImageManager()

    /// Creates a new PhotoKit library service backed by `PHCachingImageManager`.
    public init() {}

    /// Returns the current macOS Photos Library authorization state.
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

    /// Fetches curated Smart Albums (Recents, RAW, Favorites, Panoramas) and user albums.
    ///
    /// Returns:
    ///   An ordered list of non-empty `PhotosAlbum` entries (always including Recents).
    ///
    /// Throws:
    ///   `PhotosServiceError.unauthorized` if Photos access has not been granted.
    public func fetchAlbums() throws -> [PhotosAlbum] {
        guard currentAccessState().canRead else {
            throw PhotosServiceError.unauthorized
        }

        var albums: [PhotosAlbum] = []
        let smartSubtypes: [(PHAssetCollectionSubtype, String, String)] = [
            (.smartAlbumUserLibrary, "Recents", "clock"),
            (.smartAlbumRAW, "RAW", "camera.aperture"),
            (.smartAlbumFavorites, "Favorites", "heart"),
            (.smartAlbumPanoramas, "Panoramas", "pano")
        ]

        let imageFetchOptions = PHFetchOptions()
        imageFetchOptions.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)

        for (subtype, fallbackTitle, icon) in smartSubtypes {
            let collections = PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: subtype, options: nil)
            collections.enumerateObjects { collection, _, _ in
                let count = PHAsset.fetchAssets(in: collection, options: imageFetchOptions).count
                if count > 0 || subtype == .smartAlbumUserLibrary {
                    albums.append(
                        PhotosAlbum(
                            id: collection.localIdentifier,
                            title: collection.localizedTitle ?? fallbackTitle,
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
            let count = PHAsset.fetchAssets(in: collection, options: imageFetchOptions).count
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

    /// Fetches photo assets from a specific Apple Photos album.
    ///
    /// Args:
    ///   albumID: The `PHAssetCollection.localIdentifier` of the album to read.
    ///   limit: Maximum number of most recent image assets to retrieve.
    ///
    /// Returns:
    ///   Chronologically sorted `PhotoAsset` values with RAW resource detection.
    ///
    /// Throws:
    ///   `PhotosServiceError.unauthorized` if Photos access has not been granted.
    public func fetchAssets(inAlbumID albumID: String, limit: Int = 250) throws -> [PhotoAsset] {
        guard currentAccessState().canRead else {
            throw PhotosServiceError.unauthorized
        }

        let collections = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [albumID], options: nil)
        guard let collection = collections.firstObject else { return [] }

        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        options.fetchLimit = limit

        let result = PHAsset.fetchAssets(in: collection, options: options)
        var assets: [PhotoAsset] = []
        assets.reserveCapacity(result.count)

        result.enumerateObjects { phAsset, _, _ in
            let resources = PHAssetResource.assetResources(for: phAsset)
            let rawResource = resources.first {
                $0.type == .alternatePhoto ||
                EXIFExtractor.supportedRAWExtensions.contains(($0.originalFilename as NSString).pathExtension.lowercased())
            }
            let primaryName = rawResource?.originalFilename ?? resources.first?.originalFilename ?? "\(phAsset.localIdentifier).img"
            let isRAW = rawResource != nil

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
                    id: "ph-\(phAsset.localIdentifier)",
                    filename: primaryName,
                    origin: .photoLibrary(localIdentifier: phAsset.localIdentifier),
                    metadata: meta
                )
            )
        }

        return assets.reversed()
    }

    /// Loads a Tier 1 fast thumbnail via `PHCachingImageManager` for filmstrip display.
    ///
    /// Args:
    ///   localIdentifier: The `PHAsset.localIdentifier` of the photo.
    ///   targetSize: Desired bounding dimensions in pixels.
    ///
    /// Returns:
    ///   A high-quality thumbnail `CGImage` suitable for filmstrip display.
    ///
    /// Throws:
    ///   `PhotosServiceError.assetNotFound` if the asset does not exist.
    ///   `PhotosServiceError.imageDataUnavailable` if the thumbnail cannot be rendered.
    public func loadThumbnail(localIdentifier: String, targetSize: CGSize = CGSize(width: 320, height: 320)) async throws -> CGImage {
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil)
        guard let phAsset = fetched.firstObject else {
            throw PhotosServiceError.assetNotFound
        }

        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = true

        return try await withCheckedThrowingContinuation { continuation in
            var resumed = false
            self.imageManager.requestImage(
                for: phAsset,
                targetSize: targetSize,
                contentMode: .aspectFit,
                options: options
            ) { image, info in
                guard !resumed else { return }
                let isDegraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
                if isDegraded { return }
                resumed = true
                if let nsImage = image,
                   let cgImage = nsImage.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                    continuation.resume(returning: cgImage)
                } else {
                    let msg = (info?[PHImageErrorKey] as? Error)?.localizedDescription ?? "No CGImage returned"
                    continuation.resume(throwing: PhotosServiceError.imageDataUnavailable(msg))
                }
            }
        }
    }

    /// Loads Tier 2 original RAW or image bytes plus full EXIF metadata for GPU decode.
    ///
    /// Prefers the original camera RAW `PHAssetResource` when available so `CIRAWFilter`
    /// can demosaic the full 16-bit sensor data on Metal.
    ///
    /// Args:
    ///   localIdentifier: The `PHAsset.localIdentifier` of the photo.
    ///
    /// Returns:
    ///   A tuple containing raw file `data`, an `isRAW` flag, and extracted `EXIFMetadata`.
    ///
    /// Throws:
    ///   `PhotosServiceError.assetNotFound` if the asset does not exist.
    ///   `PhotosServiceError.imageDataUnavailable` if data cannot be fetched (e.g., offline iCloud).
    public func loadOriginalData(localIdentifier: String) async throws -> (data: Data, isRAW: Bool, metadata: EXIFMetadata) {
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil)
        guard let phAsset = fetched.firstObject else {
            throw PhotosServiceError.assetNotFound
        }

        let resources = PHAssetResource.assetResources(for: phAsset)
        let rawResource = resources.first {
            EXIFExtractor.supportedRAWExtensions.contains(($0.originalFilename as NSString).pathExtension.lowercased())
        }

        if let rawResource {
            let data = try await readResourceData(rawResource)
            let meta = extractEXIFFromData(data, fallbackAsset: phAsset, isRAW: true)
            return (data, true, meta)
        }

        let options = PHImageRequestOptions()
        options.version = .current
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .highQualityFormat

        let data: Data = try await withCheckedThrowingContinuation { continuation in
            self.imageManager.requestImageDataAndOrientation(for: phAsset, options: options) { data, _, _, info in
                if let data {
                    continuation.resume(returning: data)
                } else {
                    let msg = (info?[PHImageErrorKey] as? Error)?.localizedDescription ?? "Unavailable (possibly iCloud offline)"
                    continuation.resume(throwing: PhotosServiceError.imageDataUnavailable(msg))
                }
            }
        }
        let meta = extractEXIFFromData(data, fallbackAsset: phAsset, isRAW: false)
        return (data, false, meta)
    }

    private func readResourceData(_ resource: PHAssetResource) async throws -> Data {
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true

        return try await withCheckedThrowingContinuation { continuation in
            var buffer = Data()
            PHAssetResourceManager.default().requestData(for: resource, options: options) { chunk in
                buffer.append(chunk)
            } completionHandler: { error in
                if let error {
                    continuation.resume(throwing: PhotosServiceError.imageDataUnavailable(error.localizedDescription))
                } else {
                    continuation.resume(returning: buffer)
                }
            }
        }
    }

    private func extractEXIFFromData(_ data: Data, fallbackAsset: PHAsset, isRAW: Bool) -> EXIFMetadata {
        var meta = EXIFMetadata(
            captureDate: fallbackAsset.creationDate,
            pixelWidth: fallbackAsset.pixelWidth,
            pixelHeight: fallbackAsset.pixelHeight,
            latitude: fallbackAsset.location?.coordinate.latitude,
            longitude: fallbackAsset.location?.coordinate.longitude,
            isRAW: isRAW
        )
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            return meta
        }
        if let w = props[kCGImagePropertyPixelWidth] as? Int { meta.pixelWidth = w }
        if let h = props[kCGImagePropertyPixelHeight] as? Int { meta.pixelHeight = h }
        if let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            meta.cameraMake = (tiff[kCGImagePropertyTIFFMake] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            meta.cameraModel = (tiff[kCGImagePropertyTIFFModel] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            meta.lensModel = (exif[kCGImagePropertyExifLensModel] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            meta.focalLengthMM = exif[kCGImagePropertyExifFocalLength] as? Double
            meta.apertureFNumber = exif[kCGImagePropertyExifFNumber] as? Double
            meta.shutterSpeedSeconds = exif[kCGImagePropertyExifExposureTime] as? Double
            if let isos = exif[kCGImagePropertyExifISOSpeedRatings] as? [Int], let first = isos.first {
                meta.iso = first
            }
        }
        return meta
    }
}
