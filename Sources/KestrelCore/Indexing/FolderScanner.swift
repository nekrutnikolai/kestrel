import CryptoKit
import Foundation

/// Recursively scans local folders and SD cards for RAW and standard photographic files,
/// extracting Tier 1 EXIF metadata with bounded concurrency and cancellation support.
public struct FolderScanner: Sendable {
    /// Maximum number of files inspected concurrently during a folder scan.
    public let maxConcurrentFiles: Int

    /// Creates a folder scanner with bounded task concurrency.
    ///
    /// Args:
    ///   maxConcurrentFiles: Maximum parallel file inspection tasks (default `12`).
    public init(maxConcurrentFiles: Int = 12) {
        self.maxConcurrentFiles = max(1, maxConcurrentFiles)
    }

    /// Recursively scans a folder for supported RAW and standard photo files.
    ///
    /// Extracts Tier 1 EXIF headers concurrently using a sliding concurrency window
    /// without decoding full pixel buffers, and honors Swift task cancellation.
    ///
    /// Args:
    ///   folderURL: Root directory (e.g., SD card `DCIM` folder or local shoot folder).
    ///
    /// Returns:
    ///   Chronologically sorted `PhotoAsset` entries with collision-safe partial-content IDs.
    ///
    /// Throws:
    ///   `CancellationError` if the parent task is cancelled during scanning, or I/O errors if readable files fail fingerprinting.
    public func scan(folderURL: URL) async throws -> [PhotoAsset] {
        try Task.checkCancellation()
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: folderURL,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .creationDateKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else {
            return []
        }

        var candidateURLs: [URL] = []
        while let next = enumerator.nextObject() as? URL {
            try Task.checkCancellation()
            let values = try? next.resourceValues(forKeys: [.isRegularFileKey])
            if values?.isRegularFile == true && EXIFExtractor.isSupportedImageURL(next) {
                candidateURLs.append(next)
            }
        }

        guard !candidateURLs.isEmpty else { return [] }

        let limit = min(maxConcurrentFiles, candidateURLs.count)
        return try await withThrowingTaskGroup(of: PhotoAsset.self, returning: [PhotoAsset].self) { group in
            var nextIndex = 0

            for _ in 0..<limit {
                let url = candidateURLs[nextIndex]
                nextIndex += 1
                group.addTask {
                    try Task.checkCancellation()
                    return try Self.inspectFile(at: url)
                }
            }

            var results: [PhotoAsset] = []
            results.reserveCapacity(candidateURLs.count)

            while let asset = try await group.next() {
                results.append(asset)
                if nextIndex < candidateURLs.count {
                    let url = candidateURLs[nextIndex]
                    nextIndex += 1
                    group.addTask {
                        try Task.checkCancellation()
                        return try Self.inspectFile(at: url)
                    }
                }
            }

            results.sort(by: PhotoAsset.chronologicalOrder)
            return results
        }
    }

    private static func inspectFile(at url: URL) throws -> PhotoAsset {
        let id = try stableAssetID(for: url)
        let meta = EXIFExtractor.extract(from: url)
        return PhotoAsset(
            id: id,
            filename: url.lastPathComponent,
            origin: .localFile(url),
            metadata: meta
        )
    }

    /// Computes a fast, collision-safe deterministic asset ID from filename, byte size, and first 64 KB.
    ///
    /// Args:
    ///   url: Local file URL to fingerprint.
    ///
    /// Returns:
    ///   A 24-character lowercase hexadecimal SHA-256 prefix identifier.
    ///
    /// Throws:
    ///   Filesystem errors if the file attributes or initial bytes cannot be read.
    public static func stableAssetID(for url: URL) throws -> String {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs[.size] as? UInt64) ?? 0
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let chunk = try handle.read(upToCount: 65_536) ?? Data()

        var hasher = SHA256()
        hasher.update(data: Data(url.lastPathComponent.utf8))
        var leSize = size.littleEndian
        withUnsafeBytes(of: &leSize) { hasher.update(bufferPointer: $0) }
        hasher.update(data: chunk)

        let digest = hasher.finalize()
        return digest.prefix(12).map { String(format: "%02x", $0) }.joined()
    }
}
