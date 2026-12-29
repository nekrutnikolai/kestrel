import CryptoKit
import Foundation

/// Recursively scans local folders / SD cards for RAW and standard photographic files,
/// extracting Tier-1 EXIF metadata and computing stable partial-content asset IDs.
public struct FolderScanner: Sendable {
    public init() {}

    /// Recursively scans a folder for supported RAW and standard photo files.
    ///
    /// Extracts Tier 1 EXIF headers concurrently without decoding full pixel buffers.
    ///
    /// Args:
    ///   folderURL: Root directory (e.g., SD card DCIM folder or local shoot folder).
    ///
    /// Returns:
    ///   Chronologically sorted `PhotoAsset` entries with stable partial-content IDs.
    ///
    /// Throws:
    ///   Filesystem errors if enumeration fails unexpectedly.
    public func scan(folderURL: URL) async throws -> [PhotoAsset] {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: folderURL,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .creationDateKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else {
            return []
        }

        var candidateURLs: [URL] = []
        while let next = enumerator.nextObject() as? URL {
            let values = try? next.resourceValues(forKeys: [.isRegularFileKey])
            if values?.isRegularFile == true && EXIFExtractor.isSupportedImageURL(next) {
                candidateURLs.append(next)
            }
        }

        return await withTaskGroup(of: PhotoAsset.self, returning: [PhotoAsset].self) { group in
            for url in candidateURLs {
                group.addTask {
                    let meta = EXIFExtractor.extract(from: url)
                    let id = Self.stableAssetID(for: url)
                    return PhotoAsset(
                        id: id,
                        filename: url.lastPathComponent,
                        origin: .localFile(url),
                        metadata: meta
                    )
                }
            }

            var results: [PhotoAsset] = []
            results.reserveCapacity(candidateURLs.count)
            for await asset in group {
                results.append(asset)
            }
            return results.sorted { lhs, rhs in
                switch (lhs.metadata.captureDate, rhs.metadata.captureDate) {
                case let (l?, r?) where l != r:
                    return l < r
                default:
                    return lhs.filename.localizedStandardCompare(rhs.filename) == .orderedAscending
                }
            }
        }
    }

    /// Computes a fast, deterministic asset ID from filename, byte size, and first 64 KB.
    ///
    /// Args:
    ///   url: Local file URL to fingerprint.
    ///
    /// Returns:
    ///   A 24-character lowercase hexadecimal identifier.
    public static func stableAssetID(for url: URL) -> String {
        var hasher = SHA256()
        hasher.update(data: Data(url.lastPathComponent.utf8))
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let size = attrs[.size] as? UInt64 {
            var leSize = size.littleEndian
            withUnsafeBytes(of: &leSize) { hasher.update(bufferPointer: $0) }
        }
        if let handle = try? FileHandle(forReadingFrom: url) {
            defer { try? handle.close() }
            if let chunk = try? handle.read(upToCount: 65_536) {
                hasher.update(data: chunk)
            }
        }
        let digest = hasher.finalize()
        return digest.prefix(12).map { String(format: "%02x", $0) }.joined()
    }
}
