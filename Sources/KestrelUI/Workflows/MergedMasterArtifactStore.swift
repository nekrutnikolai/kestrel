import CoreGraphics
import Foundation
import ImageIO
import KestrelCore
import UniformTypeIdentifiers

/// Disk-backed artifact storage for generated Panorama and Focus Stack diagnostics and deep-zoom
/// tile pyramids (`alignment.png`, `preview.jpg`, and `tiles/`).
///
/// Follows Apple's Human Interface Guidelines
/// (https://developer.apple.com/design/human-interface-guidelines) by persisting lightweight
/// diagnostic previews and deep-zoom tiles off the main actor under a bounded LRU disk quota so
/// alignment overlays and `1:1` inspection survive export, album switches, and app relaunches
/// without holding multi-gigabyte 16-bit buffers in Unified Memory.
public enum MergedMasterArtifactStore {
    /// Maximum disk budget (`1 GiB`) enforced across persisted merged-master artifact folders.
    public static let maxDiskCacheBytes: Int64 = 1_024 * 1_024 * 1_024

    private static let alignmentFilename = "alignment.png"
    private static let coverageFilename = "coverage.png"
    private static let previewFilename = "preview.jpg"
    private static let referenceFilename = "reference.jpg"
    private static let tilesDirectoryName = "tiles"
    private static let manifestFilename = "manifest.json"
    private static let previewJPEGQuality: Double = 0.92
    private static let maxPreviewDimension = 8_192

    /// Serial queue synchronizing all artifact writes, pyramid relocations, and LRU quota sweeps.
    private static let ioQueue = DispatchQueue(
        label: "com.nekrutnikolai.kestrel.artifact-store",
        qos: .utility
    )

    /// Returns the default Application Support root directory (`~/Library/Application Support/Kestrel/MergedArtifacts`).
    ///
    /// Returns:
    ///   File URL pointing to the persistent artifact root directory.
    public static func defaultRootDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                .appendingPathComponent("Library", isDirectory: true)
                .appendingPathComponent("Application Support", isDirectory: true)
        return base
            .appendingPathComponent("Kestrel", isDirectory: true)
            .appendingPathComponent("MergedArtifacts", isDirectory: true)
    }

    /// Persists panorama diagnostic images (`alignment.png`, `preview.jpg`) and any staged
    /// deep-zoom `tiles/` pyramid off `@MainActor`, then enforces the LRU disk cache quota.
    ///
    /// Args:
    ///   masterID: Unique persisted master identifier used as the folder name under `rootDirectory`.
    ///   groupID: Originating `PhotoGroup.id` linked to the stitch.
    ///   sourceAssetIDs: Ordered source frame identifiers included in the sweep.
    ///   result: Computed `PanoramaResult` whose artifacts should be persisted.
    ///   rootDirectory: Destination root directory (defaults to `defaultRootDirectory()`).
    ///
    /// Returns:
    ///   A `MergedMasterRecord` populated with absolute paths for all persisted artifacts, or `nil`
    ///   if the directory could not be created or no artifacts could be written.
    public static func persistPanoramaArtifacts(
        masterID: String,
        groupID: String,
        sourceAssetIDs: [String],
        result: PanoramaResult,
        rootDirectory: URL = defaultRootDirectory()
    ) async -> MergedMasterRecord? {
        let sanitizedFolderName = sanitizedDirectoryName(for: masterID)
        return await Task.detached(priority: .utility) {
            ioQueue.sync {
                autoreleasepool {
                    let fm = FileManager.default
                    let masterDir = rootDirectory.appendingPathComponent(sanitizedFolderName, isDirectory: true)
                    do {
                        try fm.createDirectory(at: masterDir, withIntermediateDirectories: true)
                    } catch {
                        return nil
                    }

                    var alignmentMapPath: String?
                    if let alignmentImage = result.alignmentMapImage {
                        let alignmentURL = masterDir.appendingPathComponent(alignmentFilename, isDirectory: false)
                        if writeLosslessPNG(alignmentImage, to: alignmentURL) {
                            alignmentMapPath = alignmentURL.path
                        }
                    }

                    var displayPreviewPath: String?
                    let previewSource = result.displayPreviewImage ?? result.stitchedImage
                    let previewURL = masterDir.appendingPathComponent(previewFilename, isDirectory: false)
                    if writeOpaqueDisplayP3JPEG(
                        previewSource,
                        quality: previewJPEGQuality,
                        maxDimension: maxPreviewDimension,
                        to: previewURL
                    ) {
                        displayPreviewPath = previewURL.path
                    }

                    var tilePyramidPath: String?
                    let tilesDestURL = masterDir.appendingPathComponent(tilesDirectoryName, isDirectory: true)
                    if let stagingURL = result.tilePyramidURL {
                        let stagingManifest = stagingURL.appendingPathComponent(manifestFilename, isDirectory: false)
                        if fm.fileExists(atPath: stagingManifest.path) {
                            if relocateTilePyramid(from: stagingURL, to: tilesDestURL, fileManager: fm) {
                                tilePyramidPath = tilesDestURL.path
                            }
                        }
                    } else {
                        let existingManifest = tilesDestURL.appendingPathComponent(manifestFilename, isDirectory: false)
                        if fm.fileExists(atPath: existingManifest.path) {
                            tilePyramidPath = tilesDestURL.path
                        }
                    }

                    guard alignmentMapPath != nil || displayPreviewPath != nil || tilePyramidPath != nil else {
                        return nil
                    }

                    try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: masterDir.path)
                    enforceDiskQuotaUnlocked(
                        maxBytes: maxDiskCacheBytes,
                        excludingMasterID: masterID,
                        rootDirectory: rootDirectory
                    )

                    return MergedMasterRecord(
                        masterID: masterID,
                        sourceGroupID: groupID,
                        sourceAssetIDs: sourceAssetIDs,
                        exportedAssetID: nil,
                        kind: .panorama,
                        projection: result.resolvedProjection,
                        pixelWidth: result.pixelWidth,
                        pixelHeight: result.pixelHeight,
                        matchedFeatureCount: result.matchedFeatureCount,
                        fusedSliceCount: sourceAssetIDs.count,
                        elapsedSeconds: result.elapsedSeconds,
                        alignmentMapPath: alignmentMapPath,
                        coverageMapPath: nil,
                        displayPreviewPath: displayPreviewPath,
                        tilePyramidDir: tilePyramidPath,
                        createdAt: Date()
                    )
                }
            }
        }.value
    }

    /// Persists focus-stack preview and diagnostic images (`preview.jpg`, `coverage.png`, and
    /// `reference.jpg`) off `@MainActor` under a serialized I/O queue, then enforces the LRU disk
    /// cache quota.
    ///
    /// Follows Apple's Human Interface Guidelines
    /// (https://developer.apple.com/design/human-interface-guidelines) so merged focus stacks retain
    /// fast previews, split-compare reference frames, and slice coverage maps across album switches
    /// and app relaunches.
    ///
    /// Args:
    ///   masterID: Unique persisted master identifier used as the folder name under `rootDirectory`.
    ///   groupID: Originating `PhotoGroup.id` linked to the focus stack.
    ///   sourceAssetIDs: Ordered source slice identifiers included in the stack.
    ///   result: Computed `FocusStackResult` whose artifacts should be persisted.
    ///   rootDirectory: Destination root directory (defaults to `defaultRootDirectory()`).
    ///
    /// Returns:
    ///   A `MergedMasterRecord` populated with absolute paths for all persisted artifacts, or `nil`
    ///   if the directory could not be created or no artifacts could be written.
    public static func persistFocusStackArtifacts(
        masterID: String,
        groupID: String,
        sourceAssetIDs: [String],
        result: FocusStackResult,
        rootDirectory: URL = defaultRootDirectory()
    ) async -> MergedMasterRecord? {
        let sanitizedFolderName = sanitizedDirectoryName(for: masterID)
        return await Task.detached(priority: .utility) {
            ioQueue.sync {
                autoreleasepool {
                    let fm = FileManager.default
                    let masterDir = rootDirectory.appendingPathComponent(sanitizedFolderName, isDirectory: true)
                    do {
                        try fm.createDirectory(at: masterDir, withIntermediateDirectories: true)
                    } catch {
                        return nil
                    }

                    var displayPreviewPath: String?
                    let previewSource = result.displayPreviewImage ?? result.fusedImage
                    let previewURL = masterDir.appendingPathComponent(previewFilename, isDirectory: false)
                    if writeOpaqueDisplayP3JPEG(
                        previewSource,
                        quality: previewJPEGQuality,
                        maxDimension: maxPreviewDimension,
                        to: previewURL
                    ) {
                        displayPreviewPath = previewURL.path
                    }

                    var coverageMapPath: String?
                    if let coverageImage = result.coverageMapImage {
                        let coverageURL = masterDir.appendingPathComponent(coverageFilename, isDirectory: false)
                        if writeLosslessPNG(coverageImage, to: coverageURL) {
                            coverageMapPath = coverageURL.path
                        }
                    }

                    var wroteReference = false
                    if let referenceImage = result.referencePreviewImage {
                        let referenceURL = masterDir.appendingPathComponent(referenceFilename, isDirectory: false)
                        wroteReference = writeOpaqueDisplayP3JPEG(
                            referenceImage,
                            quality: previewJPEGQuality,
                            maxDimension: maxPreviewDimension,
                            to: referenceURL
                        )
                    }

                    guard displayPreviewPath != nil || coverageMapPath != nil || wroteReference else {
                        return nil
                    }

                    try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: masterDir.path)
                    enforceDiskQuotaUnlocked(
                        maxBytes: maxDiskCacheBytes,
                        excludingMasterID: masterID,
                        rootDirectory: rootDirectory
                    )

                    return MergedMasterRecord(
                        masterID: masterID,
                        sourceGroupID: groupID,
                        sourceAssetIDs: sourceAssetIDs,
                        exportedAssetID: nil,
                        kind: .focusBracket,
                        projection: nil,
                        pixelWidth: result.pixelWidth,
                        pixelHeight: result.pixelHeight,
                        matchedFeatureCount: 0,
                        fusedSliceCount: result.fusedSliceCount,
                        elapsedSeconds: result.elapsedSeconds,
                        alignmentMapPath: nil,
                        coverageMapPath: coverageMapPath,
                        displayPreviewPath: displayPreviewPath,
                        tilePyramidDir: nil,
                        createdAt: Date()
                    )
                }
            }
        }.value
    }

    /// Synchronously decodes a persisted PNG or JPEG artifact image without polluting ImageIO's
    /// global cache.
    ///
    /// Args:
    ///   path: Absolute file path to an image artifact, or `nil`.
    ///
    /// Returns:
    ///   An immediately decoded `CGImage`, or `nil` if missing or unreadable.
    public static func loadCGImage(atPath path: String?) -> CGImage? {
        guard let path, !path.isEmpty else { return nil }
        return autoreleasepool {
            guard FileManager.default.fileExists(atPath: path) else { return nil }
            let url = URL(fileURLWithPath: path, isDirectory: false)
            let sourceOptions: [CFString: Any] = [
                kCGImageSourceShouldCache: false
            ]
            guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary) else {
                return nil
            }
            let decodeOptions: [CFString: Any] = [
                kCGImageSourceShouldCache: false,
                kCGImageSourceShouldCacheImmediately: true
            ]
            return CGImageSourceCreateImageAtIndex(source, 0, decodeOptions as CFDictionary)
        }
    }

    /// Loads `manifest.json` from a persisted tile pyramid directory path.
    ///
    /// Args:
    ///   path: Absolute directory path containing `manifest.json`, or `nil`.
    ///
    /// Returns:
    ///   Decoded `PanoramaTilePyramidManifest`, or `nil` if absent or invalid.
    public static func loadManifest(tilePyramidDir path: String?) -> PanoramaTilePyramidManifest? {
        guard let path, !path.isEmpty else { return nil }
        return PanoramaTilePyramidManifest.load(from: URL(fileURLWithPath: path, isDirectory: true))
    }

    /// Computes total allocated disk usage in bytes beneath `rootDirectory`.
    ///
    /// Args:
    ///   rootDirectory: Artifact cache root directory to measure.
    ///
    /// Returns:
    ///   Total disk size in bytes across regular files, or `0` if the directory does not exist.
    public static func directorySizeBytes(rootDirectory: URL = defaultRootDirectory()) -> Int64 {
        ioQueue.sync {
            directorySizeBytesUnlocked(rootDirectory: rootDirectory)
        }
    }

    private static func directorySizeBytesUnlocked(rootDirectory: URL) -> Int64 {
        let fm = FileManager.default
        guard fm.fileExists(atPath: rootDirectory.path) else { return 0 }
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey]
        guard let enumerator = fm.enumerator(
            at: rootDirectory,
            includingPropertiesForKeys: Array(keys),
            options: []
        ) else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: keys),
                  values.isRegularFile == true else {
                continue
            }
            let bytes = values.totalFileAllocatedSize ?? values.fileSize ?? 0
            total += Int64(bytes)
        }
        return total
    }

    /// Removes only heavy `tiles/` subdirectories across persisted master folders while preserving
    /// lightweight `alignment.png`, `coverage.png`, `reference.jpg`, and `preview.jpg` diagnostics.
    ///
    /// Args:
    ///   rootDirectory: Artifact cache root directory to prune.
    public static func clearTilePyramids(rootDirectory: URL = defaultRootDirectory()) {
        ioQueue.sync {
            let fm = FileManager.default
            guard let entries = try? fm.contentsOfDirectory(
                at: rootDirectory,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: []
            ) else {
                return
            }
            for folder in entries {
                guard (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
                    continue
                }
                let tilesURL = folder.appendingPathComponent(tilesDirectoryName, isDirectory: true)
                if fm.fileExists(atPath: tilesURL.path) {
                    try? fm.removeItem(at: tilesURL)
                }
            }
        }
    }

    /// Enforces an LRU disk cache quota under `rootDirectory`, sweeping dot-prefixed crash
    /// leftovers first, evicting oldest `tiles/` pyramids next, and deleting oldest master
    /// directories only if still over budget.
    ///
    /// Args:
    ///   maxBytes: Target maximum disk size in bytes (defaults to `maxDiskCacheBytes`).
    ///   excludingMasterID: Optional master identifier protected from eviction during an active write.
    ///   rootDirectory: Artifact cache root directory to enforce.
    public static func enforceDiskQuota(
        maxBytes: Int64 = maxDiskCacheBytes,
        excludingMasterID: String? = nil,
        rootDirectory: URL = defaultRootDirectory()
    ) {
        ioQueue.sync {
            enforceDiskQuotaUnlocked(
                maxBytes: maxBytes,
                excludingMasterID: excludingMasterID,
                rootDirectory: rootDirectory
            )
        }
    }

    private static func isCrashLeftover(name: String) -> Bool {
        name.hasSuffix(".tmp")
            || name.hasPrefix(".tiles-old-")
            || name.hasPrefix(".tiles-tmp-")
    }

    private static func folderUsage(for folderURL: URL, tilesURL: URL, fileManager fm: FileManager) -> (totalBytes: Int64, tilesBytes: Int64, hasTiles: Bool) {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey]
        let tilesPrefix = tilesURL.standardizedFileURL.path + "/"
        var hasTiles = fm.fileExists(atPath: tilesURL.path)
        var totalBytes: Int64 = 0
        var tilesBytes: Int64 = 0
        var leftoversToRemove: [URL] = []

        guard let enumerator = fm.enumerator(
            at: folderURL,
            includingPropertiesForKeys: Array(keys),
            options: []
        ) else {
            return (0, 0, hasTiles)
        }

        for case let entryURL as URL in enumerator {
            let name = entryURL.lastPathComponent
            if isCrashLeftover(name: name) {
                leftoversToRemove.append(entryURL)
                enumerator.skipDescendants()
                continue
            }
            guard let values = try? entryURL.resourceValues(forKeys: keys),
                  values.isRegularFile == true else {
                continue
            }
            let bytes = Int64(values.totalFileAllocatedSize ?? values.fileSize ?? 0)
            totalBytes += bytes
            if hasTiles && entryURL.standardizedFileURL.path.hasPrefix(tilesPrefix) {
                tilesBytes += bytes
            }
        }

        for leftover in leftoversToRemove {
            try? fm.removeItem(at: leftover)
        }
        hasTiles = hasTiles && fm.fileExists(atPath: tilesURL.path)
        return (totalBytes, tilesBytes, hasTiles)
    }

    private static func enforceDiskQuotaUnlocked(
        maxBytes: Int64,
        excludingMasterID: String?,
        rootDirectory: URL
    ) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: rootDirectory,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: []
        ) else {
            return
        }

        struct FolderEntry {
            let name: String
            let url: URL
            let tilesURL: URL
            let hasTiles: Bool
            let tilesBytes: Int64
            let totalBytes: Int64
            let modifiedAt: Date
        }

        let excludedName = excludingMasterID.map { sanitizedDirectoryName(for: $0) }
        var folders: [FolderEntry] = []
        var totalBytes: Int64 = 0

        for url in entries {
            let name = url.lastPathComponent
            if isCrashLeftover(name: name) {
                try? fm.removeItem(at: url)
                continue
            }
            guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .contentModificationDateKey]),
                  values.isDirectory == true else {
                continue
            }
            let tilesURL = url.appendingPathComponent(tilesDirectoryName, isDirectory: true)
            let usage = folderUsage(for: url, tilesURL: tilesURL, fileManager: fm)
            totalBytes += usage.totalBytes
            folders.append(
                FolderEntry(
                    name: name,
                    url: url,
                    tilesURL: tilesURL,
                    hasTiles: usage.hasTiles,
                    tilesBytes: usage.tilesBytes,
                    totalBytes: usage.totalBytes,
                    modifiedAt: values.contentModificationDate ?? .distantPast
                )
            )
        }

        guard totalBytes > maxBytes else { return }
        let evictable = folders
            .filter { entry in
                guard let excludedName else { return true }
                return entry.name != excludedName && entry.name != excludingMasterID
            }
            .sorted { $0.modifiedAt < $1.modifiedAt }

        var remainingFolderBytes: [URL: Int64] = [:]
        for entry in evictable {
            remainingFolderBytes[entry.url] = entry.totalBytes
        }

        // Pass 1: evict oldest heavy `tiles/` pyramids first, keeping lightweight diagnostics intact.
        for entry in evictable where entry.hasTiles {
            guard totalBytes > maxBytes else { return }
            if (try? fm.removeItem(at: entry.tilesURL)) != nil {
                totalBytes = max(0, totalBytes - entry.tilesBytes)
                remainingFolderBytes[entry.url] = max(0, entry.totalBytes - entry.tilesBytes)
            }
        }

        // Pass 2: if still over budget, evict oldest entire artifact folders.
        for entry in evictable {
            guard totalBytes > maxBytes else { return }
            let bytes = remainingFolderBytes[entry.url] ?? entry.totalBytes
            if (try? fm.removeItem(at: entry.url)) != nil {
                totalBytes = max(0, totalBytes - bytes)
            }
        }
    }

    // MARK: - Private Helpers

    private static func sanitizedDirectoryName(for masterID: String) -> String {
        let trimmed = masterID.trimmingCharacters(in: .whitespacesAndNewlines)
        let replaced = trimmed
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: ":", with: "_")
        if replaced.isEmpty || replaced == "." || replaced == ".." {
            return "master_\(UUID().uuidString)"
        }
        return replaced
    }

    private static func writeLosslessPNG(_ image: CGImage, to url: URL) -> Bool {
        let fm = FileManager.default
        let tempURL = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp", isDirectory: false)
        guard let dest = CGImageDestinationCreateWithURL(
            tempURL as CFURL,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            return false
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else {
            try? fm.removeItem(at: tempURL)
            return false
        }
        return atomicallyReplace(targetURL: url, with: tempURL, fileManager: fm)
    }

    private static func writeOpaqueDisplayP3JPEG(
        _ image: CGImage,
        quality: Double,
        maxDimension: Int,
        to url: URL
    ) -> Bool {
        guard let opaqueImage = renderOpaqueDisplayP3RGB(image, maxDimension: maxDimension) else {
            return false
        }
        let fm = FileManager.default
        let tempURL = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp", isDirectory: false)
        guard let dest = CGImageDestinationCreateWithURL(
            tempURL as CFURL,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return false
        }
        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: min(1.0, max(0.1, quality))
        ]
        CGImageDestinationAddImage(dest, opaqueImage, options as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            try? fm.removeItem(at: tempURL)
            return false
        }
        return atomicallyReplace(targetURL: url, with: tempURL, fileManager: fm)
    }

    private static func renderOpaqueDisplayP3RGB(_ image: CGImage, maxDimension: Int) -> CGImage? {
        let srcWidth = max(1, image.width)
        let srcHeight = max(1, image.height)
        let longestEdge = max(srcWidth, srcHeight)
        let needsDownsample = longestEdge > maxDimension

        guard let displayP3 = CGColorSpace(name: CGColorSpace.displayP3) else {
            return image
        }
        let alpha = image.alphaInfo
        let isOpaque = (alpha == .none || alpha == .noneSkipFirst || alpha == .noneSkipLast)
        if !needsDownsample,
           isOpaque,
           image.bitsPerComponent == 8,
           image.colorSpace?.name == CGColorSpace.displayP3 {
            return image
        }

        let targetWidth: Int
        let targetHeight: Int
        if needsDownsample {
            let scale = Double(maxDimension) / Double(longestEdge)
            targetWidth = max(1, Int((Double(srcWidth) * scale).rounded()))
            targetHeight = max(1, Int((Double(srcHeight) * scale).rounded()))
        } else {
            targetWidth = srcWidth
            targetHeight = srcHeight
        }

        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: targetWidth,
            height: targetHeight,
            bitsPerComponent: 8,
            bytesPerRow: targetWidth * 4,
            space: displayP3,
            bitmapInfo: bitmapInfo
        ) else {
            return image
        }
        ctx.interpolationQuality = needsDownsample ? .high : .default
        ctx.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
        return ctx.makeImage()
    }

    private static func atomicallyReplace(targetURL: URL, with tempURL: URL, fileManager fm: FileManager) -> Bool {
        do {
            if fm.fileExists(atPath: targetURL.path) {
                _ = try fm.replaceItemAt(targetURL, withItemAt: tempURL)
            } else {
                try fm.moveItem(at: tempURL, to: targetURL)
            }
            return true
        } catch {
            try? fm.removeItem(at: tempURL)
            return false
        }
    }

    private static func relocateTilePyramid(from stagingURL: URL, to destURL: URL, fileManager fm: FileManager) -> Bool {
        let stdStaging = stagingURL.standardizedFileURL
        let stdDest = destURL.standardizedFileURL
        if stdStaging == stdDest {
            return true
        }

        let parentDir = destURL.deletingLastPathComponent()
        let backupURL = parentDir.appendingPathComponent(".tiles-old-\(UUID().uuidString)", isDirectory: true)
        let copyTempURL = parentDir.appendingPathComponent(".tiles-tmp-\(UUID().uuidString)", isDirectory: true)
        let hadExisting = fm.fileExists(atPath: destURL.path)

        if hadExisting {
            do {
                try fm.moveItem(at: destURL, to: backupURL)
            } catch {
                return false
            }
        }

        do {
            try fm.moveItem(at: stagingURL, to: destURL)
            if hadExisting {
                try? fm.removeItem(at: backupURL)
            }
            return true
        } catch {
            // Fallback for cross-volume moves (EXDEV).
            do {
                try fm.copyItem(at: stagingURL, to: copyTempURL)
                try fm.moveItem(at: copyTempURL, to: destURL)
                try? fm.removeItem(at: stagingURL)
                if hadExisting {
                    try? fm.removeItem(at: backupURL)
                }
                return true
            } catch {
                try? fm.removeItem(at: copyTempURL)
                if hadExisting {
                    try? fm.moveItem(at: backupURL, to: destURL)
                }
                return false
            }
        }
    }
}
