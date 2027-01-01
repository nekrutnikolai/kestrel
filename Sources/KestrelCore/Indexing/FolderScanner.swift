import CryptoKit
import Foundation
import os

/// Recursively scans local folders and SD cards for RAW and standard photographic files,
/// extracting Tier 1 EXIF metadata with bounded concurrency and cancellation support.
public struct FolderScanner: Sendable {
    private static let logger = Logger(subsystem: "com.nekrutnikolai.kestrel", category: "FolderScanner")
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
        var results = try await withThrowingTaskGroup(of: PhotoAsset?.self, returning: [PhotoAsset].self) { group in
            var nextIndex = 0

            for _ in 0..<limit {
                let url = candidateURLs[nextIndex]
                nextIndex += 1
                group.addTask {
                    try Task.checkCancellation()
                    return Self.inspectFileIgnoringReadErrors(at: url)
                }
            }

            var collected: [PhotoAsset] = []
            collected.reserveCapacity(candidateURLs.count)

            while let maybeAsset = try await group.next() {
                if let asset = maybeAsset {
                    collected.append(asset)
                }
                if nextIndex < candidateURLs.count {
                    let url = candidateURLs[nextIndex]
                    nextIndex += 1
                    group.addTask {
                        try Task.checkCancellation()
                        return Self.inspectFileIgnoringReadErrors(at: url)
                    }
                }
            }

            return collected
        }

        // Deterministic chronological order, disambiguating byte-identical copies in separate subfolders.
        results.sort { lhs, rhs in
            if lhs.metadata.captureDate != rhs.metadata.captureDate {
                return PhotoAsset.chronologicalOrder(lhs, rhs)
            }
            return Self.originPath(for: lhs) < Self.originPath(for: rhs)
        }
        var seenIDs = Set<String>(minimumCapacity: results.count)
        for idx in results.indices {
            let asset = results[idx]
            if seenIDs.insert(asset.id).inserted {
                continue
            }
            let pathDigest = SHA256.hash(data: Data(Self.originPath(for: asset).utf8))
                .prefix(4)
                .map { String(format: "%02x", $0) }
                .joined()
            var disambiguated = "\(asset.id)-\(pathDigest)"
            var counter = 2
            while !seenIDs.insert(disambiguated).inserted {
                disambiguated = "\(asset.id)-\(pathDigest)-\(counter)"
                counter += 1
            }
            results[idx] = PhotoAsset(
                id: disambiguated,
                filename: asset.filename,
                origin: asset.origin,
                metadata: asset.metadata
            )
        }
        results.sort(by: PhotoAsset.chronologicalOrder)
        return results
    }

    private static func originPath(for asset: PhotoAsset) -> String {
        switch asset.origin {
        case let .localFile(url):
            return url.path
        case let .photoLibrary(localIdentifier):
            return localIdentifier
        }
    }

    private static func inspectFileIgnoringReadErrors(at url: URL) -> PhotoAsset? {
        do {
            return try inspectFile(at: url)
        } catch {
            logger.warning("Skipping unreadable file \(url.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return nil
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
