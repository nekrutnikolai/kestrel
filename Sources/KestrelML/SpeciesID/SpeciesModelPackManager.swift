@preconcurrency import CoreML
import CryptoKit
import Foundation
import KestrelCore
import OSLog

/// Single downloadable file entry declared inside a remote `SpeciesModelPackManifest`.
public struct SpeciesModelPackArtifact: Hashable, Codable, Sendable {
    public let filename: String
    public let url: URL
    public let sha256: String
    public let byteSize: Int64?

    /// Creates a downloadable model pack artifact entry.
    ///
    /// Args:
    ///   filename: Relative destination path inside the installed pack directory (e.g., `"part0.mlmodelc.zip"` or `"species_embeddings.bin"`).
    ///   url: HTTPS download URL for this artifact.
    ///   sha256: Expected lowercase hexadecimal SHA-256 digest.
    ///   byteSize: Optional expected size in bytes for progress weighting.
    public init(filename: String, url: URL, sha256: String, byteSize: Int64? = nil) {
        self.filename = filename
        self.url = url
        self.sha256 = sha256
        self.byteSize = byteSize
    }
}

/// JSON manifest describing a versioned BioCLIP 2.5 wildlife species model pack.
public struct SpeciesModelPackManifest: Hashable, Codable, Sendable {
    public let version: String
    public let modelFamily: String?
    public let embeddingDimension: Int?
    public let embeddingsFilename: String?
    public let taxonomyFilename: String?
    public let geoPriorFilename: String?
    public let artifacts: [SpeciesModelPackArtifact]?

    /// Creates a model pack manifest.
    ///
    /// Args:
    ///   version: Semantic or dated pack identifier (e.g., `"bioclip-2.5-vith14-fp16-v1"`).
    ///   modelFamily: Optional architecture identifier (defaults to `"bioclip-2.5-vith14"`).
    ///   embeddingDimension: Optional embedding vector dimension (defaults to `1024`).
    ///   embeddingsFilename: Optional binary or JSON species embeddings file name.
    ///   taxonomyFilename: Optional species taxonomy metadata JSON file name.
    ///   geoPriorFilename: Optional offline geo-prior JSON file name.
    ///   artifacts: Optional list of remote downloadable artifacts with SHA-256 digests.
    public init(
        version: String,
        modelFamily: String? = "bioclip-2.5-vith14",
        embeddingDimension: Int? = 1024,
        embeddingsFilename: String? = nil,
        taxonomyFilename: String? = nil,
        geoPriorFilename: String? = nil,
        artifacts: [SpeciesModelPackArtifact]? = nil
    ) {
        self.version = version
        self.modelFamily = modelFamily
        self.embeddingDimension = embeddingDimension
        self.embeddingsFilename = embeddingsFilename
        self.taxonomyFilename = taxonomyFilename
        self.geoPriorFilename = geoPriorFilename
        self.artifacts = artifacts
    }
}

/// Resolved filesystem layout for an active installed BioCLIP 2.5 model pack.
public struct InstalledModelPackDescriptor: Hashable, Codable, Sendable {
    public let version: String
    public let directoryPath: String
    public let aneOpFraction: Double
    public let usedGPUFallback: Bool
    public let installedAt: Date

    /// Convenience `URL` pointing to the installed version directory.
    public var directoryURL: URL {
        URL(fileURLWithPath: directoryPath, isDirectory: true)
    }

    /// Creates an installed model pack descriptor.
    ///
    /// Args:
    ///   version: Installed pack version identifier.
    ///   directoryPath: Absolute path under `~/Library/Application Support/Kestrel/Models/<version>/`.
    ///   aneOpFraction: Measured `MLComputePlan` ANE operation fraction.
    ///   usedGPUFallback: Whether `.cpuAndGPU` fallback was required on this machine.
    ///   installedAt: Installation timestamp.
    public init(
        version: String,
        directoryPath: String,
        aneOpFraction: Double,
        usedGPUFallback: Bool,
        installedAt: Date = Date()
    ) {
        self.version = version
        self.directoryPath = directoryPath
        self.aneOpFraction = aneOpFraction
        self.usedGPUFallback = usedGPUFallback
        self.installedAt = installedAt
    }
}

/// Result summary returned after cleaning superseded Apple E5 compiled Core ML caches.
public struct E5CacheCleanupResult: Hashable, Sendable {
    public let inspectedCacheURL: URL
    public let removedItemCount: Int
    public let reclaimedBytes: Int64

    /// Creates an E5 cache cleanup summary.
    ///
    /// Args:
    ///   inspectedCacheURL: Resolved `com.apple.e5rt.e5bundlecache` directory path.
    ///   removedItemCount: Number of stale cache entries removed.
    ///   reclaimedBytes: Total disk space reclaimed in bytes.
    public init(inspectedCacheURL: URL, removedItemCount: Int, reclaimedBytes: Int64) {
        self.inspectedCacheURL = inspectedCacheURL
        self.removedItemCount = removedItemCount
        self.reclaimedBytes = reclaimedBytes
    }
}

/// Manages installation, local import, SHA-256-verified download, version switching, and
/// E5 compiled cache cleanup for on-demand BioCLIP 2.5 Core ML model packs (ADR-004).
///
/// Storage layout:
/// - Active packs: `~/Library/Application Support/Kestrel/Models/<version>/`
/// - Active descriptor: `~/Library/Application Support/Kestrel/Models/active_pack.json`
/// - Compiled E5 cache cleanup target: `~/Library/Caches/<bundle-id>/com.apple.e5rt.e5bundlecache`
public actor SpeciesModelPackManager {
    private static let logger = Logger(subsystem: "com.nekrutnikolai.kestrel", category: "SpeciesModelPackManager")
    private static let activePackFilename = "active_pack.json"
    private static let manifestFilename = "manifest.json"

    /// Root models storage directory (`~/Library/Application Support/Kestrel/Models/` by default).
    public let modelsRootURL: URL
    /// Root caches directory (`~/Library/Caches/` by default).
    public let cachesRootURL: URL
    /// Bundle identifier used to locate `com.apple.e5rt.e5bundlecache`.
    public let bundleIdentifier: String

    private let urlSession: URLSession
    private var currentStatus: ModelPackStatus
    private var activeDescriptor: InstalledModelPackDescriptor?

    /// Creates a model pack manager.
    ///
    /// Args:
    ///   modelsRootURL: Optional override for the model storage root (defaults to `~/Library/Application Support/Kestrel/Models`).
    ///   cachesRootURL: Optional override for the macOS Caches root (defaults to `~/Library/Caches`).
    ///   bundleIdentifier: Optional bundle ID override for E5 cache lookup (defaults to `Bundle.main.bundleIdentifier ?? "com.nekrutnikolai.kestrel"`).
    ///   urlSession: `URLSession` used for manifest and artifact downloads (defaults to `.shared`).
    public init(
        modelsRootURL: URL? = nil,
        cachesRootURL: URL? = nil,
        bundleIdentifier: String? = nil,
        urlSession: URLSession = .shared
    ) {
        let fm = FileManager.default
        if let modelsRootURL {
            self.modelsRootURL = modelsRootURL
        } else {
            let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
            self.modelsRootURL = appSupport
                .appendingPathComponent("Kestrel", isDirectory: true)
                .appendingPathComponent("Models", isDirectory: true)
        }

        if let cachesRootURL {
            self.cachesRootURL = cachesRootURL
        } else {
            self.cachesRootURL = fm.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches", isDirectory: true)
        }

        self.bundleIdentifier = bundleIdentifier
            ?? Bundle.main.bundleIdentifier
            ?? "com.nekrutnikolai.kestrel"
        self.urlSession = urlSession
        self.currentStatus = .notInstalled
        self.activeDescriptor = nil
    }

    /// Returns the current lifecycle state of the BioCLIP 2.5 model pack, re-validating disk presence if needed.
    ///
    /// Returns:
    ///   Current `ModelPackStatus` (`.notInstalled`, `.installing`, `.ready`, or `.failed`).
    public func status() -> ModelPackStatus {
        if case .installing = currentStatus {
            return currentStatus
        }

        if let descriptor = loadPersistedActiveDescriptor(),
           Self.directoryHasAllCompiledParts(descriptor.directoryURL) {
            activeDescriptor = descriptor
            let ready = ModelPackStatus.ready(
                version: descriptor.version,
                aneOpFraction: descriptor.aneOpFraction,
                storagePath: descriptor.directoryPath
            )
            currentStatus = ready
            return ready
        }

        activeDescriptor = nil
        if case .failed = currentStatus {
            return currentStatus
        }
        currentStatus = .notInstalled
        return .notInstalled
    }

    /// Returns the active installed model pack descriptor when a valid pack is installed on disk.
    ///
    /// Returns:
    ///   `InstalledModelPackDescriptor` if present and valid, or `nil`.
    public func currentInstalledPack() -> InstalledModelPackDescriptor? {
        _ = status()
        return activeDescriptor
    }

    /// Imports an offline BioCLIP 2.5 model pack from a local folder into
    /// `~/Library/Application Support/Kestrel/Models/<version>/`.
    ///
    /// Verifies `part0..part3.mlmodelc` (or compiles `part0..part3.mlpackage` on demand via Core ML)
    /// alongside any species embeddings binary/JSON manifest, cleans up superseded E5 caches when
    /// switching or upgrading model versions, and verifies ANE placement via `MLComputePlan`.
    ///
    /// Args:
    ///   directoryURL: Local directory containing the 4 split BioCLIP parts and species bank files.
    ///
    /// Returns:
    ///   Updated `ModelPackStatus.ready(version:aneOpFraction:storagePath:)`.
    ///
    /// Throws:
    ///   `SpeciesIDError` if required parts are missing, compilation fails, or disk copy fails.
    public func importLocalModelPack(from directoryURL: URL) async throws -> ModelPackStatus {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: directoryURL.path, isDirectory: &isDir), isDir.boolValue else {
            let err = SpeciesIDError.invalidModelPack("Selected path is not an existing directory: \(directoryURL.path)")
            currentStatus = .failed(err.localizedDescription)
            throw err
        }

        currentStatus = .installing(stage: "Validating local model pack", progress: 0.1)

        do {
            let manifest = try loadOptionalManifest(in: directoryURL)
            let version = sanitizeVersionName(manifest?.version ?? directoryURL.lastPathComponent)
            try fm.createDirectory(at: modelsRootURL, withIntermediateDirectories: true)

            let destinationURL = modelsRootURL.appendingPathComponent(version, isDirectory: true)
            let stagingURL = modelsRootURL.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: stagingURL, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: stagingURL) }

            // 1. Validate & copy/compile part0..part3 (.mlmodelc preferred, .mlpackage compiled automatically).
            for partIndex in 0..<BioCLIPNeuralEngineEncoder.partCount {
                try Task.checkCancellation()
                let progress = 0.15 + Double(partIndex) * 0.15
                currentStatus = .installing(stage: "Preparing BioCLIP part \(partIndex + 1) of 4", progress: progress)

                let compiledSrc = directoryURL.appendingPathComponent("part\(partIndex).mlmodelc", isDirectory: true)
                let packageSrc = directoryURL.appendingPathComponent("part\(partIndex).mlpackage", isDirectory: true)
                let compiledDst = stagingURL.appendingPathComponent("part\(partIndex).mlmodelc", isDirectory: true)

                if fm.fileExists(atPath: compiledSrc.path) {
                    try fm.copyItem(at: compiledSrc, to: compiledDst)
                } else if fm.fileExists(atPath: packageSrc.path) {
                    let tempCompiled = try await Self.compileModelPackage(at: packageSrc)
                    defer { try? fm.removeItem(at: tempCompiled) }
                    try fm.copyItem(at: tempCompiled, to: compiledDst)
                } else {
                    throw SpeciesIDError.missingModelPart(partIndex: partIndex, expectedPath: compiledSrc.path)
                }
            }

            // 2. Copy supporting species embeddings, taxonomy JSON, geo-prior, and manifest files.
            currentStatus = .installing(stage: "Copying species embeddings & taxonomy", progress: 0.80)
            let copiedBankArtifact = try copySupportingPackFiles(from: directoryURL, to: stagingURL, manifest: manifest)
            if !copiedBankArtifact {
                Self.logger.warning("Imported BioCLIP pack at \(directoryURL.path, privacy: .public) does not contain a species embedding bank; offline classification will need a taxonomy bank file.")
            }

            // 3. Atomically swap destination version directory.
            let previousVersion = activeDescriptor?.version ?? loadPersistedActiveDescriptor()?.version
            if fm.fileExists(atPath: destinationURL.path) {
                try fm.removeItem(at: destinationURL)
            }
            try fm.moveItem(at: stagingURL, to: destinationURL)

            // 4. Clean superseded E5 compiled caches whenever switching/upgrading versions.
            if previousVersion != nil {
                _ = cleanupSupersededE5Caches()
            }

            // 5. Inspect ANE placement via MLComputePlan.
            currentStatus = .installing(stage: "Verifying Apple Neural Engine compute plan", progress: 0.92)
            let computeSummary = try await BioCLIPNeuralEngineEncoder.inspectComputeSummary(in: destinationURL)

            let descriptor = InstalledModelPackDescriptor(
                version: version,
                directoryPath: destinationURL.path,
                aneOpFraction: computeSummary.overallANEFraction,
                usedGPUFallback: computeSummary.usedGPUFallback
            )
            try persistActiveDescriptor(descriptor)
            activeDescriptor = descriptor

            let ready = ModelPackStatus.ready(
                version: descriptor.version,
                aneOpFraction: descriptor.aneOpFraction,
                storagePath: descriptor.directoryPath
            )
            currentStatus = ready
            return ready
        } catch {
            currentStatus = .failed(error.localizedDescription)
            throw error
        }
    }

    /// Downloads a versioned BioCLIP 2.5 model pack from a JSON manifest URL, verifying every
    /// artifact's SHA-256 checksum before installing and cleaning up superseded E5 caches.
    ///
    /// Args:
    ///   manifestURL: Remote (or file) URL to a `SpeciesModelPackManifest` JSON document.
    ///   onProgress: Progress callback receiving normalized completion values in `[0.0, 1.0]`.
    ///
    /// Returns:
    ///   Updated `ModelPackStatus.ready(version:aneOpFraction:storagePath:)`.
    ///
    /// Throws:
    ///   `SpeciesIDError.networkFailure`, `SpeciesIDError.checksumMismatch`, or `SpeciesIDError.invalidModelPack`.
    public func downloadModelPack(
        from manifestURL: URL,
        onProgress: @Sendable (Double) -> Void
    ) async throws -> ModelPackStatus {
        currentStatus = .installing(stage: "Downloading pack manifest", progress: 0.02)
        onProgress(0.02)

        do {
            let (manifestData, manifestResponse) = try await urlSession.data(from: manifestURL)
            if let http = manifestResponse as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                throw SpeciesIDError.networkFailure("Manifest HTTP status \(http.statusCode).")
            }

            let manifest: SpeciesModelPackManifest
            do {
                manifest = try JSONDecoder().decode(SpeciesModelPackManifest.self, from: manifestData)
            } catch {
                throw SpeciesIDError.invalidModelPack("Malformed manifest JSON: \(error.localizedDescription)")
            }

            guard let artifacts = manifest.artifacts, !artifacts.isEmpty else {
                throw SpeciesIDError.invalidModelPack("Manifest contains no downloadable artifacts.")
            }

            let fm = FileManager.default
            try fm.createDirectory(at: modelsRootURL, withIntermediateDirectories: true)
            let stagingURL = modelsRootURL.appendingPathComponent(".download-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: stagingURL, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: stagingURL) }

            // Save manifest alongside downloaded files.
            try manifestData.write(to: stagingURL.appendingPathComponent(Self.manifestFilename), options: .atomic)

            let totalExpectedBytes = max(1, artifacts.reduce(Int64(0)) { $0 + max(1, $1.byteSize ?? 1) })
            var completedBytes: Int64 = 0

            for (index, artifact) in artifacts.enumerated() {
                try Task.checkCancellation()
                let stageLabel = "Downloading \(artifact.filename) (\(index + 1)/\(artifacts.count))"
                let startFraction = 0.05 + 0.75 * (Double(completedBytes) / Double(totalExpectedBytes))
                currentStatus = .installing(stage: stageLabel, progress: startFraction)
                onProgress(startFraction)

                let sanitizedRelPath = try sanitizeRelativePath(artifact.filename)
                let targetFileURL = stagingURL.appendingPathComponent(sanitizedRelPath)
                try fm.createDirectory(at: targetFileURL.deletingLastPathComponent(), withIntermediateDirectories: true)

                let priorCompletedBytes = completedBytes
                let digestHex = try await downloadAndHashArtifact(artifact, to: targetFileURL) { bytesWritten in
                    let estArtifactSize = max(1, artifact.byteSize ?? bytesWritten)
                    let itemFraction = min(1.0, Double(bytesWritten) / Double(estArtifactSize))
                    let aggregate = (Double(priorCompletedBytes) + itemFraction * Double(artifact.byteSize ?? 1)) / Double(totalExpectedBytes)
                    onProgress(min(0.80, 0.05 + 0.75 * aggregate))
                }

                let expectedHex = artifact.sha256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard digestHex == expectedHex else {
                    throw SpeciesIDError.checksumMismatch(
                        filename: artifact.filename,
                        expected: expectedHex,
                        actual: digestHex
                    )
                }

                // Extract .zip archives safely into staging directory if an artifact is a zipped .mlmodelc/.mlpackage.
                if targetFileURL.pathExtension.lowercased() == "zip" {
                    try extractZipArchive(at: targetFileURL, into: stagingURL)
                    try? fm.removeItem(at: targetFileURL)
                }

                completedBytes += max(1, artifact.byteSize ?? 1)
            }

            onProgress(0.85)
            let readyStatus = try await importLocalModelPack(from: stagingURL)
            onProgress(1.0)
            return readyStatus
        } catch {
            currentStatus = .failed(error.localizedDescription)
            throw error
        }
    }

    /// Removes superseded compiled Apple E5 Core ML cache files under
    /// `~/Library/Caches/<bundle-id>/com.apple.e5rt.e5bundlecache` to prevent unbounded multi-GB disk bloat
    /// (`docs/research/species-id/README.md:54`).
    ///
    /// Args:
    ///   keepNewestSeconds: Optional grace window in seconds; entries older than this are removed (`nil` removes all cached bundles so the newly activated model version recompiles cleanly).
    ///
    /// Returns:
    ///   `E5CacheCleanupResult` reporting removed entry count and reclaimed bytes.
    @discardableResult
    public func cleanupSupersededE5Caches(keepNewestSeconds: TimeInterval? = nil) -> E5CacheCleanupResult {
        let e5CacheURL = cachesRootURL
            .appendingPathComponent(bundleIdentifier, isDirectory: true)
            .appendingPathComponent("com.apple.e5rt.e5bundlecache", isDirectory: true)

        let fm = FileManager.default
        guard fm.fileExists(atPath: e5CacheURL.path) else {
            return E5CacheCleanupResult(inspectedCacheURL: e5CacheURL, removedItemCount: 0, reclaimedBytes: 0)
        }

        var removedCount = 0
        var reclaimedBytes: Int64 = 0
        let now = Date()

        guard let children = try? fm.contentsOfDirectory(
            at: e5CacheURL,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey, .isDirectoryKey],
            options: []
        ) else {
            return E5CacheCleanupResult(inspectedCacheURL: e5CacheURL, removedItemCount: 0, reclaimedBytes: 0)
        }

        for entryURL in children {
            if let grace = keepNewestSeconds,
               let values = try? entryURL.resourceValues(forKeys: [.contentModificationDateKey]),
               let modDate = values.contentModificationDate,
               now.timeIntervalSince(modDate) < grace {
                continue
            }

            let entryBytes = Self.directorySizeBytes(at: entryURL)
            do {
                try fm.removeItem(at: entryURL)
                removedCount += 1
                reclaimedBytes += entryBytes
            } catch {
                Self.logger.warning("Could not delete E5 cache entry \(entryURL.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }

        if removedCount > 0 {
            let mb = Double(reclaimedBytes) / 1_048_576.0
            Self.logger.info("Cleaned \(removedCount) superseded E5 cache entries (reclaimed \(String(format: "%.1f", mb), privacy: .public) MB).")
        }

        return E5CacheCleanupResult(
            inspectedCacheURL: e5CacheURL,
            removedItemCount: removedCount,
            reclaimedBytes: reclaimedBytes
        )
    }

    /// Computes total disk usage in bytes of the active model pack weights and macOS E5 compiled cache.
    ///
    /// Returns:
    ///   Tuple `(weightsBytes, e5CacheBytes)` for display in Settings → Wildlife ID.
    public func diskFootprintBytes() -> (weightsBytes: Int64, e5CacheBytes: Int64) {
        let weightsBytes = activeDescriptor.map { Self.directorySizeBytes(at: $0.directoryURL) } ?? 0
        let e5CacheURL = cachesRootURL
            .appendingPathComponent(bundleIdentifier, isDirectory: true)
            .appendingPathComponent("com.apple.e5rt.e5bundlecache", isDirectory: true)
        let e5Bytes = Self.directorySizeBytes(at: e5CacheURL)
        return (weightsBytes, e5Bytes)
    }

    /// Computes the lowercase hexadecimal SHA-256 digest of a file on disk using streaming reads.
    ///
    /// Args:
    ///   fileURL: Local file URL to hash.
    ///
    /// Returns:
    ///   64-character lowercase hex SHA-256 digest string.
    ///
    /// Throws:
    ///   File I/O errors if the file cannot be read.
    public static func sha256Hex(ofFileAt fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while autoreleasepool(invoking: {
            let chunk = handle.readData(ofLength: 1_048_576)
            if chunk.isEmpty { return false }
            hasher.update(data: chunk)
            return true
        }) {}
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Private Helpers

    private nonisolated static func compileModelPackage(at packageURL: URL) async throws -> URL {
        try await MLModel.compileModel(at: packageURL)
    }

    private final class ArtifactDownloadProgressDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        private let onProgressBytes: @Sendable (Int64) -> Void

        init(onProgressBytes: @escaping @Sendable (Int64) -> Void) {
            self.onProgressBytes = onProgressBytes
        }

        func urlSession(
            _ session: URLSession,
            downloadTask: URLSessionDownloadTask,
            didWriteData bytesWritten: Int64,
            totalBytesWritten: Int64,
            totalBytesExpectedToWrite: Int64
        ) {
            onProgressBytes(totalBytesWritten)
        }

        func urlSession(
            _ session: URLSession,
            downloadTask: URLSessionDownloadTask,
            didFinishDownloadingTo location: URL
        ) {
            // File relocation is handled by the async `URLSession.download(from:delegate:)` return value.
        }
    }

    private func downloadAndHashArtifact(
        _ artifact: SpeciesModelPackArtifact,
        to destinationURL: URL,
        onBytesWritten: @Sendable (Int64) -> Void
    ) async throws -> String {
        let (progressStream, progressContinuation) = AsyncStream<Int64>.makeStream(
            bufferingPolicy: .bufferingNewest(1)
        )
        let delegate = ArtifactDownloadProgressDelegate { written in
            progressContinuation.yield(written)
        }
        let session = self.urlSession
        let artifactURL = artifact.url
        let downloadTask = Task<(URL, URLResponse), Error> {
            defer { progressContinuation.finish() }
            return try await session.download(from: artifactURL, delegate: delegate)
        }

        let (tempURL, response) = try await withTaskCancellationHandler {
            for await written in progressStream {
                onBytesWritten(written)
            }
            return try await downloadTask.value
        } onCancel: {
            downloadTask.cancel()
        }
        defer { try? FileManager.default.removeItem(at: tempURL) }

        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw SpeciesIDError.networkFailure("Download of \(artifact.filename) returned HTTP \(http.statusCode).")
        }

        let fm = FileManager.default
        if fm.fileExists(atPath: destinationURL.path) {
            try fm.removeItem(at: destinationURL)
        }
        do {
            try fm.moveItem(at: tempURL, to: destinationURL)
        } catch {
            try fm.copyItem(at: tempURL, to: destinationURL)
        }

        if let attrs = try? fm.attributesOfItem(atPath: destinationURL.path),
           let fileSize = (attrs[.size] as? NSNumber)?.int64Value {
            onBytesWritten(fileSize)
        }

        return try await Task.detached(priority: .userInitiated) {
            try Self.sha256Hex(ofFileAt: destinationURL)
        }.value
    }

    private func extractZipArchive(at zipURL: URL, into destinationDirectory: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-x", "-k", zipURL.path, destinationDirectory.path]
        let stderrPipe = Pipe()
        process.standardError = stderrPipe
        try process.run()
        // Drain stderr before waiting for exit to prevent >64 KB pipe buffer deadlocks.
        let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            let errMsg = String(data: errData, encoding: .utf8) ?? "ditto exited with status \(process.terminationStatus)"
            throw SpeciesIDError.invalidModelPack("Failed to extract \(zipURL.lastPathComponent): \(errMsg)")
        }
    }

    private func copySupportingPackFiles(
        from sourceDir: URL,
        to destinationDir: URL,
        manifest: SpeciesModelPackManifest?
    ) throws -> Bool {
        let fm = FileManager.default
        let items = try fm.contentsOfDirectory(at: sourceDir, includingPropertiesForKeys: nil)
        let allowedExtensions: Set<String> = ["json", "bin", "fp16", "f32", "sqlite", "db"]
        var copiedTaxonomyOrEmbeddings = false

        for item in items {
            let name = item.lastPathComponent
            if name.hasPrefix("part") && (name.hasSuffix(".mlmodelc") || name.hasSuffix(".mlpackage")) {
                continue
            }
            let ext = item.pathExtension.lowercased()
            let isExplicitManifestFile = name == manifest?.embeddingsFilename
                || name == manifest?.taxonomyFilename
                || name == manifest?.geoPriorFilename
                || name == Self.manifestFilename
            guard allowedExtensions.contains(ext) || isExplicitManifestFile else { continue }

            let dst = destinationDir.appendingPathComponent(name)
            if fm.fileExists(atPath: dst.path) {
                try fm.removeItem(at: dst)
            }
            try fm.copyItem(at: item, to: dst)

            if name.contains("species") || name.contains("embedding") || name.contains("taxonomy") || isExplicitManifestFile {
                copiedTaxonomyOrEmbeddings = true
            }
        }
        return copiedTaxonomyOrEmbeddings
    }

    private func loadOptionalManifest(in directoryURL: URL) throws -> SpeciesModelPackManifest? {
        let url = directoryURL.appendingPathComponent(Self.manifestFilename)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        do {
            return try JSONDecoder().decode(SpeciesModelPackManifest.self, from: data)
        } catch {
            throw SpeciesIDError.invalidModelPack("Could not decode manifest.json: \(error.localizedDescription)")
        }
    }

    private func persistActiveDescriptor(_ descriptor: InstalledModelPackDescriptor) throws {
        let url = modelsRootURL.appendingPathComponent(Self.activePackFilename)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(descriptor)
        try data.write(to: url, options: .atomic)
    }

    private func loadPersistedActiveDescriptor() -> InstalledModelPackDescriptor? {
        let url = modelsRootURL.appendingPathComponent(Self.activePackFilename)
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(InstalledModelPackDescriptor.self, from: data)
    }

    private func sanitizeVersionName(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        let cleaned = raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" }
        let str = String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: "-."))
        return str.isEmpty ? "bioclip-2.5-local" : str
    }

    private func sanitizeRelativePath(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("/"), !trimmed.contains("..") else {
            throw SpeciesIDError.invalidModelPack("Unsafe artifact filename '\(raw)'.")
        }
        return trimmed
    }

    private static func directoryHasAllCompiledParts(_ directoryURL: URL) -> Bool {
        let fm = FileManager.default
        for k in 0..<BioCLIPNeuralEngineEncoder.partCount {
            let partURL = directoryURL.appendingPathComponent("part\(k).mlmodelc", isDirectory: true)
            if !fm.fileExists(atPath: partURL.path) {
                return false
            }
        }
        return true
    }

    private static func directorySizeBytes(at url: URL) -> Int64 {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue {
            let attrs = try? fm.attributesOfItem(atPath: url.path)
            return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        }

        var total: Int64 = 0
        if let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) {
            for case let fileURL as URL in enumerator {
                if let vals = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                   vals.isRegularFile == true,
                   let size = vals.fileSize {
                    total += Int64(size)
                }
            }
        }
        return total
    }
}
