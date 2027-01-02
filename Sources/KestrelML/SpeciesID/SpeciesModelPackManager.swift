@preconcurrency import CoreML
import CryptoKit
import Darwin
import Foundation
import KestrelCore
import os
import OSLog

/// Shared HTTPS & SSRF network validator and redirect-blocking `URLSessionTaskDelegate`
/// used by `SpeciesModelPackManager` and `OnlineSpeciesVerifier`.
internal enum SpeciesNetworkSecurity {
    /// Strictly enforces `https://` and blocks loopback, link-local, RFC1918 private,
    /// IPv6 ULA/link-local/loopback, multicast, and `.local` hosts.
    static func validateHTTPSURL(_ url: URL) throws {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" else {
            throw SpeciesIDError.networkFailure(
                "Only HTTPS URLs are permitted (rejected scheme '\(url.scheme ?? "missing")')."
            )
        }
        guard let rawHost = url.host, !rawHost.isEmpty else {
            throw SpeciesIDError.networkFailure("URL must specify a valid hostname.")
        }

        var host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host.hasPrefix("[") && host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        if let zoneIdx = host.firstIndex(of: "%") {
            host = String(host[..<zoneIdx])
        }
        while host.hasSuffix(".") {
            host.removeLast()
        }
        guard !host.isEmpty else {
            throw SpeciesIDError.networkFailure("URL hostname is empty.")
        }

        // Block loopback and mDNS / local domain hostnames.
        if host == "localhost"
            || host.hasSuffix(".localhost")
            || host == "local"
            || host.hasSuffix(".local")
            || host == "ip6-localhost"
            || host == "ip6-loopback"
            || host == "localdomain"
            || host.hasSuffix(".localdomain") {
            throw SpeciesIDError.networkFailure("Blocked request to disallowed local host '\(host)'.")
        }

        // Check IPv4 address literals.
        var ipv4Addr = in_addr()
        if inet_pton(AF_INET, host, &ipv4Addr) == 1 {
            let ip = UInt32(bigEndian: ipv4Addr.s_addr)
            let b0 = UInt8((ip >> 24) & 0xFF)
            let b1 = UInt8((ip >> 16) & 0xFF)
            let b2 = UInt8((ip >> 8) & 0xFF)
            let b3 = UInt8(ip & 0xFF)
            if isDisallowedIPv4(b0, b1, b2, b3) {
                throw SpeciesIDError.networkFailure("Blocked request to private, loopback, or link-local IPv4 address '\(host)'.")
            }
            return
        }

        // Reject obfuscated numeric/hex/octal IPv4 hostnames (e.g. 2130706433, 0x7f000001, 0177.0.0.1).
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        if !labels.isEmpty && labels.allSatisfy({ label in
            guard !label.isEmpty else { return false }
            if label.hasPrefix("0x") {
                let hexDigits = label.dropFirst(2)
                return !hexDigits.isEmpty && hexDigits.allSatisfy(\.isHexDigit)
            }
            return label.allSatisfy(\.isNumber)
        }) {
            throw SpeciesIDError.networkFailure("Blocked request to non-canonical numeric IP host '\(host)'.")
        }

        // Check IPv6 address literals (including IPv4-mapped / IPv4-compatible / 6to4).
        var ipv6Addr = in6_addr()
        if inet_pton(AF_INET6, host, &ipv6Addr) == 1 {
            let bytes: [UInt8] = withUnsafeBytes(of: &ipv6Addr) { Array($0) }
            if isDisallowedIPv6(bytes) {
                throw SpeciesIDError.networkFailure("Blocked request to private, loopback, or link-local IPv6 address '\(host)'.")
            }
            return
        }
    }

    private static func isDisallowedIPv4(_ b0: UInt8, _ b1: UInt8, _ b2: UInt8, _ b3: UInt8) -> Bool {
        if b0 == 0 { return true }                          // 0.0.0.0/8 (unspecified)
        if b0 == 10 { return true }                         // 10.0.0.0/8 (RFC1918)
        if b0 == 100 && (b1 & 0xC0) == 64 { return true }   // 100.64.0.0/10 (CGNAT)
        if b0 == 127 { return true }                        // 127.0.0.0/8 (loopback)
        if b0 == 169 && b1 == 254 { return true }           // 169.254.0.0/16 (link-local / metadata)
        if b0 == 172 && (b1 & 0xF0) == 16 { return true }   // 172.16.0.0/12 (RFC1918)
        if b0 == 192 && b1 == 168 { return true }           // 192.168.0.0/16 (RFC1918)
        if b0 == 192 && b1 == 0 && b2 == 0 { return true }  // 192.0.0.0/24 (IETF protocol)
        if b0 >= 224 { return true }                        // 224.0.0.0/4 multicast & 240.0.0.0/4 reserved
        _ = b3
        return false
    }

    private static func isDisallowedIPv6(_ b: [UInt8]) -> Bool {
        guard b.count == 16 else { return true }
        // :: (unspecified) and ::1 (loopback)
        let first15Zero = b[0..<15].allSatisfy { $0 == 0 }
        if first15Zero && (b[15] == 0 || b[15] == 1) { return true }
        // fc00::/7 (Unique Local Address)
        if (b[0] & 0xFE) == 0xFC { return true }
        // fe80::/10 (Link-Local) and fec0::/10 (Site-Local)
        if b[0] == 0xFE && ((b[1] & 0xC0) == 0x80 || (b[1] & 0xC0) == 0xC0) { return true }
        // ff00::/8 (Multicast)
        if b[0] == 0xFF { return true }
        // IPv4-mapped ::ffff:a.b.c.d
        if b[0..<10].allSatisfy({ $0 == 0 }) && b[10] == 0xFF && b[11] == 0xFF {
            return isDisallowedIPv4(b[12], b[13], b[14], b[15])
        }
        // IPv4-compatible ::a.b.c.d
        if b[0..<12].allSatisfy({ $0 == 0 }) {
            return isDisallowedIPv4(b[12], b[13], b[14], b[15])
        }
        // 6to4 2002::/16
        if b[0] == 0x20 && b[1] == 0x02 {
            return isDisallowedIPv4(b[2], b[3], b[4], b[5])
        }
        return false
    }

    /// Creates a hardened ephemeral `URLSession` with explicit request/resource timeouts and no cookies/cache.
    static func makeHardenedSession(
        requestTimeout: TimeInterval,
        resourceTimeout: TimeInterval
    ) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = requestTimeout
        config.timeoutIntervalForResource = resourceTimeout
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }

    /// `URLSessionTaskDelegate` validating every HTTP redirect against `validateHTTPSURL`.
    final class RedirectBlockingDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        private let blockedReasonLock = OSAllocatedUnfairLock<String?>(initialState: nil)

        var blockedRedirectReason: String? {
            blockedReasonLock.withLock { $0 }
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            guard let targetURL = request.url else {
                blockedReasonLock.withLock { $0 = "Blocked HTTP redirect with missing target URL." }
                completionHandler(nil)
                return
            }
            do {
                try SpeciesNetworkSecurity.validateHTTPSURL(targetURL)
                completionHandler(request)
            } catch {
                blockedReasonLock.withLock { $0 = "Blocked HTTP redirect: \(error.localizedDescription)" }
                completionHandler(nil)
            }
        }
    }
}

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
    ///   directoryPath: Absolute path to the active pack folder (either linked in-place or under `~/Library/Application Support/Kestrel/Models/<version>/`).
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
    /// Default HTTPS manifest URL for 1-click in-app BioCLIP 2.5 model pack download.
    public static let defaultManifestURL: URL = KestrelReleaseDefaults.defaultModelPackManifestURL

    private static let logger = Logger(subsystem: "com.nekrutnikolai.kestrel", category: "SpeciesModelPackManager")
    private static let activePackFilename = "active_pack.json"
    private static let manifestFilename = "manifest.json"
    private static let thirdPartyNoticesFilename = "THIRD_PARTY_NOTICES.txt"
    private static let downloadCachePrefix = ".download-cache-"
    /// Maximum allowed remote manifest JSON size (`2 MB`).
    private static let maxManifestBytes: Int = 2 * 1024 * 1024
    /// Dedicated background I/O queue so blocking `ditto`/`unzip`/file copies/directory walks never starve Swift's cooperative pool.
    private static let ioQueue = DispatchQueue(label: "com.nekrutnikolai.kestrel.modelpack.io", qos: .utility)

    /// Returns the canonical per-user directory for downloaded BioCLIP 2.5 model packs
    /// (`~/Library/Application Support/Kestrel/Models`).
    public nonisolated static func defaultModelsRootURL() -> URL {
        KestrelReleaseDefaults.defaultModelsRootURL()
    }

    /// Returns `true` iff `path` is an absolute, non-symlink path resolving strictly inside `modelsRoot`.
    /// Delegates to `KestrelReleaseDefaults.isManagedModelPath(_:inside:)` so UI and backend always agree.
    public nonisolated static func isManagedPath(
        _ path: String,
        inside modelsRoot: URL = defaultModelsRootURL()
    ) -> Bool {
        KestrelReleaseDefaults.isManagedModelPath(path, inside: modelsRoot)
    }

    /// Computes required free disk space in bytes for downloading and unpacking `uncachedArtifacts`,
    /// applying a `1.5×` safety headroom, flooring against `KestrelReleaseDefaults.minimumRecommendedFreeDiskBytesForModelPack`
    /// minus any bytes already downloaded in `existingCacheBytes`.
    public nonisolated static func requiredFreeDiskBytes(
        for uncachedArtifacts: [SpeciesModelPackArtifact],
        existingCacheBytes: Int64 = 0
    ) -> Int64 {
        let remainingBytes: Int64 = uncachedArtifacts.reduce(Int64(0)) { acc, artifact in
            let size = max(Int64(0), artifact.byteSize ?? 0)
            return acc > Int64.max - size ? Int64.max : acc + size
        }
        let withHeadroom: Int64
        if remainingBytes >= Int64.max / 2 {
            withHeadroom = Int64.max
        } else {
            withHeadroom = remainingBytes + (remainingBytes / 2)
        }
        let fullFloor = KestrelReleaseDefaults.minimumRecommendedFreeDiskBytesForModelPack
        let clampedExisting = max(Int64(0), existingCacheBytes)
        let adjustedFloor = clampedExisting > 0
            ? max(Int64(1_500_000_000), fullFloor - clampedExisting)
            : fullFloor
        return max(withHeadroom, adjustedFloor)
    }

    /// Root models storage directory (`~/Library/Application Support/Kestrel/Models/` by default).
    public let modelsRootURL: URL
    /// Root caches directory (`~/Library/Caches/` by default).
    public let cachesRootURL: URL
    /// Bundle identifier used to locate `com.apple.e5rt.e5bundlecache`.
    public let bundleIdentifier: String

    private let urlSession: URLSession
    private var currentStatus: ModelPackStatus
    private var activeDescriptor: InstalledModelPackDescriptor?
    private var isInstalling: Bool = false

    /// Creates a model pack manager.
    ///
    /// Args:
    ///   modelsRootURL: Optional override for the model storage root (defaults to `~/Library/Application Support/Kestrel/Models`).
    ///   cachesRootURL: Optional override for the macOS Caches root (defaults to `~/Library/Caches`).
    ///   bundleIdentifier: Optional bundle ID override for E5 cache lookup (defaults to `Bundle.main.bundleIdentifier ?? "com.nekrutnikolai.kestrel"`).
    ///   urlSession: Optional `URLSession` override for manifest and artifact downloads (defaults to a hardened ephemeral session with timeouts).
    public init(
        modelsRootURL: URL? = nil,
        cachesRootURL: URL? = nil,
        bundleIdentifier: String? = nil,
        urlSession: URLSession? = nil
    ) {
        let fm = FileManager.default
        if let modelsRootURL {
            self.modelsRootURL = modelsRootURL
        } else {
            self.modelsRootURL = Self.defaultModelsRootURL()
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
        self.urlSession = urlSession ?? SpeciesNetworkSecurity.makeHardenedSession(
            requestTimeout: 30,
            resourceTimeout: 600
        )
        self.currentStatus = .notInstalled
        self.activeDescriptor = nil
    }

    /// Returns the current lifecycle state of the BioCLIP 2.5 model pack, automatically discovering
    /// user-linked packs, `.app`-bundled `Contents/Resources/ModelPack`, or `.pkg`-installed
    /// `/Library/Application Support/Kestrel/Models/` packs with zero manual configuration.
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

        if let autoDiscovered = discoverBundledOrPkgInstalledPack() {
            activeDescriptor = autoDiscovered
            let ready = ModelPackStatus.ready(
                version: autoDiscovered.version,
                aneOpFraction: autoDiscovered.aneOpFraction,
                storagePath: autoDiscovered.directoryPath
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

    /// Probes embedded `Kestrel.app/Contents/Resources/ModelPack` and system/user `.pkg` installation
    /// directories (`/Library/Application Support/Kestrel/Models/*` and `modelsRootURL/*`).
    private func discoverBundledOrPkgInstalledPack() -> InstalledModelPackDescriptor? {
        let fm = FileManager.default
        var candidateDirs: [URL] = []

        let defaultModelsRoot = Self.defaultModelsRootURL()
        let isDefaultRoot = modelsRootURL.standardizedFileURL.path == defaultModelsRoot.standardizedFileURL.path

        // 1. Embedded inside Kestrel.app/Contents/Resources/ModelPack (only when using the default root
        //    so isolated unit tests with custom modelsRootURL stay hermetic even inside bundled test hosts).
        if isDefaultRoot,
           let bundledURL = Bundle.main.resourceURL?.appendingPathComponent("ModelPack", isDirectory: true) {
            candidateDirs.append(bundledURL)
        }

        // 2. System-wide macOS .pkg installer destination (/Library/Application Support/Kestrel/Models)
        //    and user-level Models subfolders.
        var searchRoots: [URL] = [modelsRootURL]
        if isDefaultRoot {
            searchRoots.append(URL(fileURLWithPath: "/Library/Application Support/Kestrel/Models", isDirectory: true))
        }

        for root in searchRoots {
            let rootActive = root.appendingPathComponent(Self.activePackFilename)
            if let data = try? Data(contentsOf: rootActive) {
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                if let desc = try? decoder.decode(InstalledModelPackDescriptor.self, from: data),
                   Self.directoryHasAllCompiledParts(desc.directoryURL) {
                    return desc
                }
            }
            if let children = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey]) {
                let sorted = children
                    .filter { !$0.lastPathComponent.hasPrefix(".") }
                    .sorted { $0.lastPathComponent > $1.lastPathComponent }
                candidateDirs.append(contentsOf: sorted)
            }
        }

        for dir in candidateDirs where Self.directoryHasAllCompiledParts(dir) {
            let manifest = try? loadOptionalManifest(in: dir)
            let version = sanitizeVersionName(manifest?.version ?? dir.lastPathComponent)
            return InstalledModelPackDescriptor(
                version: version,
                directoryPath: dir.standardizedFileURL.path,
                aneOpFraction: 1.0,
                usedGPUFallback: false
            )
        }
        return nil
    }

    /// Returns the active installed model pack descriptor when a valid pack is installed on disk.
    ///
    /// Returns:
    ///   `InstalledModelPackDescriptor` if present and valid, or `nil`.
    public func currentInstalledPack() -> InstalledModelPackDescriptor? {
        _ = status()
        return activeDescriptor
    }

    /// Activates an offline BioCLIP 2.5 model pack from a local folder, linking pre-compiled packs
    /// in-place with zero disk duplication by default or compiling/copying into
    /// `~/Library/Application Support/Kestrel/Models/<version>/` when needed.
    ///
    /// When `copyFiles == false` and `part0.mlmodelc` through `part3.mlmodelc` already exist directly
    /// inside `directoryURL`, links the canonical directory path into `active_pack.json` without copying
    /// `1.2 GB` of weights. Otherwise compiles any `part0..part3.mlpackage` bundles on demand and copies
    /// the pack into `modelsRootURL/<version>/`. Cleans up superseded E5 caches on version switches and
    /// verifies ANE placement via `MLComputePlan`.
    ///
    /// Args:
    ///   directoryURL: Local directory containing the 4 split BioCLIP parts and optional species bank files.
    ///   copyFiles: When `false` (default), links pre-compiled `part0..part3.mlmodelc` folders in-place; when `true`, copies files into `modelsRootURL/<version>/`.
    ///
    /// Returns:
    ///   Updated `ModelPackStatus.ready(version:aneOpFraction:storagePath:)`.
    ///
    /// Throws:
    ///   `SpeciesIDError` if required parts are missing, compilation fails, or disk persistence fails.
    ///
    /// Note:
    ///   If no species taxonomy/embeddings bank exists yet in the linked folder, logs an informative notice
    ///   pointing to `docs/research/species-id/code/build_kestrel_pack.py`.
    public func importLocalModelPack(
        from directoryURL: URL,
        copyFiles: Bool = false
    ) async throws -> ModelPackStatus {
        guard !isInstalling else {
            throw SpeciesIDError.invalidModelPack("A model pack installation is already in progress.")
        }
        isInstalling = true
        defer { isInstalling = false }
        return try await performImportLocalModelPack(from: directoryURL, copyFiles: copyFiles)
    }

    private func performImportLocalModelPack(
        from directoryURL: URL,
        copyFiles: Bool,
        progressRange: ClosedRange<Double> = 0.0...1.0
    ) async throws -> ModelPackStatus {
        func scaledProgress(_ fraction: Double) -> Double {
            let clamped = min(1.0, max(0.0, fraction))
            return progressRange.lowerBound + (progressRange.upperBound - progressRange.lowerBound) * clamped
        }

        let fm = FileManager.default
        let canonicalSourceURL = directoryURL.standardizedFileURL
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: canonicalSourceURL.path, isDirectory: &isDir), isDir.boolValue else {
            let err = SpeciesIDError.invalidModelPack("Selected path is not an existing directory: \(canonicalSourceURL.path)")
            currentStatus = .failed(err.localizedDescription)
            throw err
        }

        currentStatus = .installing(stage: "Validating local model pack", progress: scaledProgress(0.1))

        do {
            let manifest = try loadOptionalManifest(in: canonicalSourceURL)
            let version = sanitizeVersionName(manifest?.version ?? canonicalSourceURL.lastPathComponent)
            try fm.createDirectory(at: modelsRootURL, withIntermediateDirectories: true)
            let previousVersion = activeDescriptor?.version ?? loadPersistedActiveDescriptor()?.version

            // Fast zero-copy in-place link path when all 4 compiled .mlmodelc parts already exist on disk.
            if !copyFiles && Self.directoryHasAllCompiledParts(canonicalSourceURL) {
                currentStatus = .installing(stage: "Verifying Apple Neural Engine compute plan", progress: scaledProgress(0.70))
                let computeSummary = try await BioCLIPNeuralEngineEncoder.inspectComputeSummary(in: canonicalSourceURL)

                if let previousVersion, previousVersion != version {
                    _ = await cleanupSupersededE5Caches()
                }

                let descriptor = InstalledModelPackDescriptor(
                    version: version,
                    directoryPath: canonicalSourceURL.path,
                    aneOpFraction: computeSummary.overallANEFraction,
                    usedGPUFallback: computeSummary.usedGPUFallback
                )
                try persistActiveDescriptor(descriptor)
                activeDescriptor = descriptor

                if (try? SpeciesTaxonomyBank.load(from: canonicalSourceURL)) == nil {
                    Self.logger.notice(
                        "Linked BioCLIP 2.5 encoder in-place at \(canonicalSourceURL.path, privacy: .public) without a species bank; run `uv run docs/research/species-id/code/build_kestrel_pack.py \"\(canonicalSourceURL.path, privacy: .public)\"` to generate species_taxonomy.json and species_embeddings.fp16."
                    )
                }

                let ready = ModelPackStatus.ready(
                    version: descriptor.version,
                    aneOpFraction: descriptor.aneOpFraction,
                    storagePath: descriptor.directoryPath
                )
                currentStatus = ready
                return ready
            }

            // Fallback compile/copy path into modelsRootURL/<version>/ (used when copyFiles == true or .mlpackage compilation is required).
            let destinationURL = modelsRootURL.appendingPathComponent(version, isDirectory: true)
            let stagingURL = modelsRootURL.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: stagingURL, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: stagingURL) }

            // 1. Validate & copy/compile part0..part3 (.mlmodelc preferred, .mlpackage compiled automatically).
            for partIndex in 0..<BioCLIPNeuralEngineEncoder.partCount {
                try Task.checkCancellation()
                let progress = scaledProgress(0.15 + Double(partIndex) * 0.15)
                currentStatus = .installing(stage: "Preparing BioCLIP part \(partIndex + 1) of 4", progress: progress)

                let compiledSrc = canonicalSourceURL.appendingPathComponent("part\(partIndex).mlmodelc", isDirectory: true)
                let packageSrc = canonicalSourceURL.appendingPathComponent("part\(partIndex).mlpackage", isDirectory: true)
                let compiledDst = stagingURL.appendingPathComponent("part\(partIndex).mlmodelc", isDirectory: true)

                if Self.isValidCompiledPartDirectory(compiledSrc) {
                    try await Self.runBlockingIO {
                        try FileManager.default.copyItem(at: compiledSrc, to: compiledDst)
                    }
                } else if fm.fileExists(atPath: packageSrc.path) {
                    let tempCompiled = try await Self.compileModelPackage(at: packageSrc)
                    defer { try? FileManager.default.removeItem(at: tempCompiled) }
                    try await Self.runBlockingIO {
                        try FileManager.default.copyItem(at: tempCompiled, to: compiledDst)
                    }
                } else {
                    throw SpeciesIDError.missingModelPart(partIndex: partIndex, expectedPath: compiledSrc.path)
                }
            }

            // 2. Copy supporting species embeddings, taxonomy JSON, geo-prior, and manifest files off cooperative pool.
            currentStatus = .installing(stage: "Copying species embeddings & taxonomy", progress: scaledProgress(0.80))
            let copiedBankArtifact = try await Self.runBlockingIO {
                try Self.copySupportingPackFiles(from: canonicalSourceURL, to: stagingURL, manifest: manifest)
            }
            if !copiedBankArtifact {
                Self.logger.notice(
                    "Imported BioCLIP pack from \(canonicalSourceURL.path, privacy: .public) does not contain a species embedding bank; generate species_taxonomy.json + species_embeddings.fp16 with build_kestrel_pack.py."
                )
            }

            // 3. Atomically swap destination version directory with backup-and-rollback safety.
            try await Self.runBlockingIO {
                try Self.atomicReplaceDirectory(at: destinationURL, with: stagingURL)
            }

            // 4. Clean superseded E5 compiled caches whenever switching/upgrading versions.
            if previousVersion != nil {
                _ = await cleanupSupersededE5Caches()
            }

            // 5. Inspect ANE placement via MLComputePlan.
            currentStatus = .installing(stage: "Verifying Apple Neural Engine compute plan", progress: scaledProgress(0.92))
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

    private struct ValidatedArtifactPlan: Sendable {
        let artifact: SpeciesModelPackArtifact
        let sanitizedRelPath: String
        let expectedHex: String
        let targetFileURL: URL
        let markerURL: URL
        let isZip: Bool
        let isAlreadyCached: Bool
    }

    /// Downloads a versioned BioCLIP 2.5 model pack from an HTTPS JSON manifest URL, verifying every
    /// artifact's HTTPS/SSRF constraints, available disk space, zip archive safety, and SHA-256 checksum
    /// before installing and cleaning up superseded E5 caches.
    ///
    /// Verified artifacts are cached in a deterministic per-version directory (`modelsRootURL/.download-cache-<version>/`)
    /// so interrupted or failed downloads resume cleanly on Retry without re-downloading verified parts.
    ///
    /// Args:
    ///   manifestURL: Remote HTTPS URL to a `SpeciesModelPackManifest` JSON document (`<= 2 MB`).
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
        guard !isInstalling else {
            throw SpeciesIDError.invalidModelPack("A model pack installation is already in progress.")
        }
        isInstalling = true
        defer { isInstalling = false }

        let progressWatermark = OSAllocatedUnfairLock<Double>(initialState: 0.0)
        let clampMonotonicProgress: @Sendable (Double) -> Double = { raw in
            progressWatermark.withLock { highest in
                let finiteRaw = raw.isFinite ? raw : highest
                let clamped = max(highest, min(1.0, max(0.0, finiteRaw)))
                highest = clamped
                return clamped
            }
        }
        func reportProgress(_ raw: Double, stage: String? = nil) {
            let clamped = clampMonotonicProgress(raw)
            if let stage {
                currentStatus = .installing(stage: stage, progress: clamped)
            }
            onProgress(clamped)
        }

        reportProgress(0.02, stage: "Downloading pack manifest")

        do {
            try SpeciesNetworkSecurity.validateHTTPSURL(manifestURL)
            let manifestData = try await downloadManifestWithCap(from: manifestURL)

            let manifest: SpeciesModelPackManifest
            do {
                manifest = try JSONDecoder().decode(SpeciesModelPackManifest.self, from: manifestData)
            } catch {
                throw SpeciesIDError.invalidModelPack("Malformed manifest JSON: \(error.localizedDescription)")
            }

            guard let artifacts = manifest.artifacts, !artifacts.isEmpty else {
                throw SpeciesIDError.invalidModelPack("Manifest contains no downloadable artifacts.")
            }

            // Pre-validate every artifact URL, relative filename, and SHA-256 hex digest before touching disk or network.
            var validatedInputs: [(artifact: SpeciesModelPackArtifact, relPath: String, expectedHex: String)] = []
            validatedInputs.reserveCapacity(artifacts.count)
            for artifact in artifacts {
                try SpeciesNetworkSecurity.validateHTTPSURL(artifact.url)
                let relPath = try Self.sanitizeRelativePath(artifact.filename)
                let expectedHex = try Self.validateSHA256Hex(artifact.sha256, filename: artifact.filename)
                validatedInputs.append((artifact: artifact, relPath: relPath, expectedHex: expectedHex))
            }

            let sanitizedVersion = sanitizeVersionName(manifest.version)
            let rootURL = modelsRootURL
            let cacheURL = rootURL.appendingPathComponent("\(Self.downloadCachePrefix)\(sanitizedVersion)", isDirectory: true)

            reportProgress(0.04, stage: "Checking cached parts & disk space")
            let immutableInputs = validatedInputs
            let plans: [ValidatedArtifactPlan] = try await Self.runBlockingIO {
                let fm = FileManager.default
                try fm.createDirectory(at: rootURL, withIntermediateDirectories: true)

                if let cacheValues = try? cacheURL.resourceValues(forKeys: [.isSymbolicLinkKey]),
                   cacheValues.isSymbolicLink == true {
                    throw SpeciesIDError.invalidModelPack("Download cache directory is an unsafe symbolic link.")
                }
                guard Self.isManagedPath(cacheURL.path, inside: rootURL) else {
                    throw SpeciesIDError.invalidModelPack("Download cache directory escapes model storage root.")
                }
                try fm.createDirectory(at: cacheURL, withIntermediateDirectories: true)

                // Save latest manifest alongside cached/downloaded files.
                try manifestData.write(to: cacheURL.appendingPathComponent(Self.manifestFilename), options: .atomic)

                var builtPlans: [ValidatedArtifactPlan] = []
                builtPlans.reserveCapacity(immutableInputs.count)

                for input in immutableInputs {
                    let targetFileURL = try Self.validatedDescendantURL(relativePath: input.relPath, in: cacheURL)
                    let markerURL = try Self.validatedDescendantURL(relativePath: "\(input.relPath).sha256", in: cacheURL)
                    let isZip = targetFileURL.pathExtension.lowercased() == "zip"
                    let isCached: Bool

                    if isZip {
                        let extractedBaseURL = targetFileURL.deletingPathExtension()
                        if Self.isValidCachedZipArtifact(
                            targetFileURL: targetFileURL,
                            markerURL: markerURL,
                            expectedHex: input.expectedHex
                        ) {
                            if fm.fileExists(atPath: targetFileURL.path) {
                                try? fm.removeItem(at: targetFileURL)
                            }
                            isCached = true
                        } else {
                            // Remove any stale marker or partial zip/part directory before re-downloading.
                            if fm.fileExists(atPath: markerURL.path) {
                                try? fm.removeItem(at: markerURL)
                            }
                            if fm.fileExists(atPath: targetFileURL.path) {
                                try? fm.removeItem(at: targetFileURL)
                            }
                            if extractedBaseURL.pathExtension.lowercased() == "mlmodelc",
                               Self.isManagedPath(extractedBaseURL.path, inside: cacheURL),
                               fm.fileExists(atPath: extractedBaseURL.path) {
                                try? fm.removeItem(at: extractedBaseURL)
                            }
                            isCached = false
                        }
                    } else {
                        if fm.fileExists(atPath: targetFileURL.path) {
                            let vals = try? targetFileURL.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
                            if vals?.isSymbolicLink != true,
                               vals?.isRegularFile == true,
                               let existingHex = try? Self.sha256Hex(ofFileAt: targetFileURL),
                               existingHex == input.expectedHex {
                                isCached = true
                            } else {
                                // Remove corrupt partial file & any sibling marker so retry fetches cleanly.
                                try? fm.removeItem(at: targetFileURL)
                                if fm.fileExists(atPath: markerURL.path) {
                                    try? fm.removeItem(at: markerURL)
                                }
                                isCached = false
                            }
                        } else {
                            if fm.fileExists(atPath: markerURL.path) {
                                try? fm.removeItem(at: markerURL)
                            }
                            isCached = false
                        }
                    }

                    builtPlans.append(
                        ValidatedArtifactPlan(
                            artifact: input.artifact,
                            sanitizedRelPath: input.relPath,
                            expectedHex: input.expectedHex,
                            targetFileURL: targetFileURL,
                            markerURL: markerURL,
                            isZip: isZip,
                            isAlreadyCached: isCached
                        )
                    )
                }

                // Pre-download free disk space check using remaining uncached artifact bytes minus existing resume cache.
                let uncachedArtifacts = builtPlans.filter { !$0.isAlreadyCached }.map(\.artifact)
                let existingCacheBytes = Self.directorySizeBytes(at: cacheURL)
                let requiredBytes = Self.requiredFreeDiskBytes(
                    for: uncachedArtifacts,
                    existingCacheBytes: existingCacheBytes
                )
                if let availableBytes = Self.availableDiskBytes(at: rootURL), availableBytes < requiredBytes {
                    let needGB = Double(requiredBytes) / 1_073_741_824.0
                    let availGB = Double(max(Int64(0), availableBytes)) / 1_073_741_824.0
                    throw SpeciesIDError.invalidModelPack(
                        String(
                            format: "Not enough free disk space to download the wildlife model (need ~%.1f GB free, found %.1f GB available).",
                            needGB,
                            availGB
                        )
                    )
                }

                return builtPlans
            }

            let totalExpectedBytes = max(Int64(1), plans.reduce(Int64(0)) { $0 + max(Int64(1), $1.artifact.byteSize ?? 1) })
            var completedBytes: Int64 = 0

            for (index, plan) in plans.enumerated() {
                try Task.checkCancellation()
                let artifact = plan.artifact
                let artifactWeight = max(Int64(1), artifact.byteSize ?? 1)

                if plan.isAlreadyCached {
                    completedBytes += artifactWeight
                    let cachedFraction = min(0.80, 0.05 + 0.75 * (Double(completedBytes) / Double(totalExpectedBytes)))
                    reportProgress(
                        cachedFraction,
                        stage: "Verified cached \(artifact.filename) (\(index + 1)/\(plans.count))"
                    )
                    continue
                }

                let stageLabel = "Downloading \(artifact.filename) (\(index + 1)/\(plans.count))"
                let startFraction = min(0.80, 0.05 + 0.75 * (Double(completedBytes) / Double(totalExpectedBytes)))
                reportProgress(startFraction, stage: stageLabel)

                let targetParentURL = plan.targetFileURL.deletingLastPathComponent()
                try await Self.runBlockingIO {
                    try FileManager.default.createDirectory(at: targetParentURL, withIntermediateDirectories: true)
                }

                let priorCompletedBytes = completedBytes
                let digestHex = try await downloadAndHashArtifact(
                    artifact,
                    to: plan.targetFileURL,
                    stageLabel: stageLabel
                ) { bytesWritten in
                    let estArtifactSize = max(Int64(1), artifact.byteSize ?? bytesWritten)
                    let itemFraction = min(1.0, max(0.0, Double(bytesWritten) / Double(estArtifactSize)))
                    let aggregate = min(
                        1.0,
                        max(0.0, (Double(priorCompletedBytes) + itemFraction * Double(artifactWeight)) / Double(totalExpectedBytes))
                    )
                    let clamped = clampMonotonicProgress(min(0.80, 0.05 + 0.75 * aggregate))
                    onProgress(clamped)
                    return clamped
                }

                guard digestHex == plan.expectedHex else {
                    try? await Self.runBlockingIO {
                        let fm = FileManager.default
                        try? fm.removeItem(at: plan.targetFileURL)
                        try? fm.removeItem(at: plan.markerURL)
                    }
                    throw SpeciesIDError.checksumMismatch(
                        filename: artifact.filename,
                        expected: plan.expectedHex,
                        actual: digestHex
                    )
                }

                // Pre-scan zip entries for Zip-Slip/symlinks, extract safely off the cooperative pool,
                // and write the `<filename>.sha256` marker ONLY after SHA-256 and extraction both succeed.
                if plan.isZip {
                    try await Self.runBlockingIO {
                        let fm = FileManager.default
                        let extractedBaseURL = plan.targetFileURL.deletingPathExtension()
                        do {
                            if extractedBaseURL.pathExtension.lowercased() == "mlmodelc",
                               Self.isManagedPath(extractedBaseURL.path, inside: cacheURL),
                               fm.fileExists(atPath: extractedBaseURL.path) {
                                try fm.removeItem(at: extractedBaseURL)
                            }
                            try Self.extractZipArchiveSafely(at: plan.targetFileURL, into: cacheURL)
                            if extractedBaseURL.pathExtension.lowercased() == "mlmodelc",
                               !Self.isValidCompiledPartDirectory(extractedBaseURL) {
                                throw SpeciesIDError.invalidModelPack(
                                    "Extracted archive \(artifact.filename) did not produce a valid compiled model part."
                                )
                            }
                            try? fm.removeItem(at: plan.targetFileURL)
                            try Data(plan.expectedHex.utf8).write(to: plan.markerURL, options: .atomic)
                        } catch {
                            try? fm.removeItem(at: plan.targetFileURL)
                            try? fm.removeItem(at: plan.markerURL)
                            if extractedBaseURL.pathExtension.lowercased() == "mlmodelc",
                               Self.isManagedPath(extractedBaseURL.path, inside: cacheURL) {
                                try? fm.removeItem(at: extractedBaseURL)
                            }
                            throw error
                        }
                    }
                }

                completedBytes += artifactWeight
                let postArtifactFraction = min(0.80, 0.05 + 0.75 * (Double(completedBytes) / Double(totalExpectedBytes)))
                reportProgress(postArtifactFraction, stage: stageLabel)
            }

            reportProgress(0.85, stage: "Installing BioCLIP model pack")
            let readyStatus = try await performImportLocalModelPack(
                from: cacheURL,
                copyFiles: true,
                progressRange: 0.85...0.98
            )
            // Delete the deterministic per-version download cache only after installation succeeds.
            try? await Self.runBlockingIO {
                if Self.isManagedPath(cacheURL.path, inside: rootURL) {
                    try? FileManager.default.removeItem(at: cacheURL)
                }
            }
            reportProgress(1.0)
            return readyStatus
        } catch is CancellationError {
            // Keep `.download-cache-<version>/` intact so Retry resumes immediately from the next unverified file.
            currentStatus = .notInstalled
            _ = status()
            throw CancellationError()
        } catch {
            // Keep `.download-cache-<version>/` intact on network/install errors so Retry resumes cleanly.
            currentStatus = .failed(error.localizedDescription)
            throw error
        }
    }

    /// Returns `true` when any `.download-cache-*` staging directory exists inside `modelsRootURL`.
    public func hasPendingDownloadCache() async -> Bool {
        let rootURL = modelsRootURL
        return (try? await Self.runBlockingIO {
            let fm = FileManager.default
            guard fm.fileExists(atPath: rootURL.path),
                  let children = try? fm.contentsOfDirectory(
                      at: rootURL,
                      includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                      options: []
                  ) else {
                return false
            }
            return children.contains { entryURL in
                guard entryURL.lastPathComponent.hasPrefix(Self.downloadCachePrefix) else { return false }
                let values = try? entryURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                return values?.isDirectory == true && values?.isSymbolicLink != true
            }
        }) ?? false
    }

    /// Removes all pending `.download-cache-*` directories directly inside `modelsRootURL`,
    /// rejecting symbolic links and verifying every canonical path lies strictly inside `modelsRootURL`.
    /// No-ops while an installation/download is actively running so staging files are never deleted mid-flight.
    public func clearPendingDownloadCache() async {
        guard !isInstalling else { return }
        await clearPendingDownloadCacheUnlocked()
    }

    private func clearPendingDownloadCacheUnlocked() async {
        let rootURL = modelsRootURL
        _ = try? await Self.runBlockingIO {
            let fm = FileManager.default
            guard fm.fileExists(atPath: rootURL.path) else { return }
            guard let children = try? fm.contentsOfDirectory(
                at: rootURL,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: []
            ) else {
                return
            }

            for entryURL in children {
                let name = entryURL.lastPathComponent
                guard name.hasPrefix(Self.downloadCachePrefix) else { continue }
                let values = try? entryURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard values?.isDirectory == true, values?.isSymbolicLink != true else {
                    Self.logger.warning("Skipping non-directory or symlinked download cache entry \(name, privacy: .public).")
                    continue
                }
                guard Self.isManagedPath(entryURL.path, inside: rootURL) else {
                    Self.logger.warning("Skipping out-of-root download cache entry \(name, privacy: .public).")
                    continue
                }
                do {
                    try fm.removeItem(at: entryURL)
                } catch {
                    Self.logger.warning("Failed removing download cache \(name, privacy: .public): \(error.localizedDescription, privacy: .public)")
                }
            }
        }
        if case .failed = currentStatus {
            currentStatus = .notInstalled
        }
        _ = status()
    }

    private nonisolated static func directorySizeBytes(at url: URL) -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .totalFileAllocatedSizeKey, .fileSizeKey],
            options: []
        ) else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let vals = try? fileURL.resourceValues(
                forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .totalFileAllocatedSizeKey, .fileSizeKey]
            ), vals.isSymbolicLink != true, vals.isRegularFile == true else { continue }
            let size = Int64(vals.totalFileAllocatedSize ?? vals.fileSize ?? 0)
            total = total > Int64.max - size ? Int64.max : total + max(0, size)
        }
        return total
    }

    /// Removes a user-managed BioCLIP 2.5 model pack from `modelsRootURL` (or unlinks an external
    /// user-selected pack without deleting external files), clears pending download caches and
    /// superseded E5 caches, and returns the refreshed `ModelPackStatus`.
    ///
    /// Never deletes directories outside `modelsRootURL` (such as external user-linked folders,
    /// `Kestrel.app/Contents/Resources/ModelPack/`, or `/Library/Application Support/Kestrel/Models/`).
    ///
    /// Returns:
    ///   Refreshed `ModelPackStatus` (`.ready` if a read-only bundled/system pack remains, else `.notInstalled`).
    ///
    /// Throws:
    ///   `SpeciesIDError.invalidModelPack` if a download or installation is currently in progress,
    ///   or filesystem errors if deleting a user-managed directory fails.
    public func removeInstalledModelPack() async throws -> ModelPackStatus {
        guard !isInstalling else {
            throw SpeciesIDError.invalidModelPack(
                "Cannot remove the wildlife model while a download or installation is in progress."
            )
        }
        isInstalling = true
        defer { isInstalling = false }

        let descriptor = activeDescriptor ?? loadPersistedActiveDescriptor() ?? discoverBundledOrPkgInstalledPack()
        let rootURL = modelsRootURL
        let activePackURL = rootURL.appendingPathComponent(Self.activePackFilename)
        let managedDirectoryToDelete: URL?
        if let descriptor, Self.isManagedPath(descriptor.directoryPath, inside: rootURL) {
            managedDirectoryToDelete = URL(fileURLWithPath: descriptor.directoryPath, isDirectory: true)
        } else {
            managedDirectoryToDelete = nil
        }

        activeDescriptor = nil
        currentStatus = .notInstalled

        try await Self.runBlockingIO {
            let fm = FileManager.default
            if fm.fileExists(atPath: activePackURL.path) {
                try fm.removeItem(at: activePackURL)
            }
            if let managedDir = managedDirectoryToDelete,
               Self.isManagedPath(managedDir.path, inside: rootURL),
               fm.fileExists(atPath: managedDir.path) {
                try fm.removeItem(at: managedDir)
            }
        }

        await clearPendingDownloadCacheUnlocked()
        _ = await cleanupSupersededE5Caches()

        let refreshed = status()
        currentStatus = refreshed
        return refreshed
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
    public func cleanupSupersededE5Caches(keepNewestSeconds: TimeInterval? = nil) async -> E5CacheCleanupResult {
        let e5CacheURL = cachesRootURL
            .appendingPathComponent(bundleIdentifier, isDirectory: true)
            .appendingPathComponent("com.apple.e5rt.e5bundlecache", isDirectory: true)

        return (try? await Self.runBlockingIO {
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
        }) ?? E5CacheCleanupResult(inspectedCacheURL: e5CacheURL, removedItemCount: 0, reclaimedBytes: 0)
    }

    /// Computes total disk usage in bytes of the active model pack weights and macOS E5 compiled cache.
    ///
    /// Returns:
    ///   Tuple `(weightsBytes, e5CacheBytes)` for display in Settings → Wildlife ID.
    public func diskFootprintBytes() async -> (weightsBytes: Int64, e5CacheBytes: Int64) {
        let activeDirURL = activeDescriptor?.directoryURL
        let e5CacheURL = cachesRootURL
            .appendingPathComponent(bundleIdentifier, isDirectory: true)
            .appendingPathComponent("com.apple.e5rt.e5bundlecache", isDirectory: true)

        return (try? await Self.runBlockingIO {
            let weightsBytes = activeDirURL.map { Self.directorySizeBytes(at: $0) } ?? 0
            let e5Bytes = Self.directorySizeBytes(at: e5CacheURL)
            return (weightsBytes, e5Bytes)
        }) ?? (0, 0)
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

    private nonisolated static func runBlockingIO<T: Sendable>(
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            ioQueue.async {
                do {
                    continuation.resume(returning: try work())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private nonisolated static func compileModelPackage(at packageURL: URL) async throws -> URL {
        try await MLModel.compileModel(at: packageURL)
    }

    private func downloadManifestWithCap(from manifestURL: URL) async throws -> Data {
        var request = URLRequest(url: manifestURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 30

        let redirectGuard = SpeciesNetworkSecurity.RedirectBlockingDelegate()
        do {
            let (asyncBytes, response) = try await urlSession.bytes(for: request, delegate: redirectGuard)

            if let blocked = redirectGuard.blockedRedirectReason {
                throw SpeciesIDError.networkFailure(blocked)
            }
            if let http = response as? HTTPURLResponse {
                guard (200...299).contains(http.statusCode) else {
                    throw Self.mapHTTPStatusError(statusCode: http.statusCode, context: "model pack manifest")
                }
                if http.expectedContentLength > Int64(Self.maxManifestBytes) {
                    throw SpeciesIDError.invalidModelPack("Manifest exceeds maximum allowed size of 2 MB.")
                }
            }

            var manifestData = Data()
            manifestData.reserveCapacity(min(Self.maxManifestBytes, max(4096, Int(response.expectedContentLength))))
            for try await byte in asyncBytes {
                try Task.checkCancellation()
                if manifestData.count >= Self.maxManifestBytes {
                    throw SpeciesIDError.invalidModelPack("Manifest exceeds maximum allowed size of 2 MB.")
                }
                manifestData.append(byte)
            }
            return manifestData
        } catch {
            if let blocked = redirectGuard.blockedRedirectReason {
                throw SpeciesIDError.networkFailure(blocked)
            }
            throw Self.mapNetworkError(error, context: "model pack manifest")
        }
    }

    private nonisolated static func mapHTTPStatusError(statusCode: Int, context: String) -> SpeciesIDError {
        switch statusCode {
        case 404:
            return .networkFailure("Model pack file not found on release host (HTTP 404).")
        case 403, 429:
            return .networkFailure("Download host rate-limited this request (HTTP \(statusCode)). Wait a minute and tap Retry.")
        case 500...599:
            return .networkFailure(
                "Download host is temporarily unavailable (HTTP \(statusCode)). Tap Retry in a moment to keep already-verified parts."
            )
        default:
            return .networkFailure(
                "Download of \(context) returned HTTP \(statusCode). Tap Retry to resume and keep already-verified parts."
            )
        }
    }

    private nonisolated static func mapNetworkError(_ error: Error, context: String) -> Error {
        if error is CancellationError {
            return error
        }
        if error is SpeciesIDError {
            return error
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .cancelled:
                return CancellationError()
            case .notConnectedToInternet:
                return SpeciesIDError.networkFailure(
                    "No internet connection while downloading \(context). Reconnect and tap Retry to keep already-verified parts."
                )
            case .timedOut:
                return SpeciesIDError.networkFailure(
                    "The download timed out while fetching \(context). Tap Retry to resume and keep already-verified parts."
                )
            case .networkConnectionLost:
                return SpeciesIDError.networkFailure(
                    "The network connection was interrupted while downloading \(context). Tap Retry to resume and keep already-verified parts."
                )
            case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
                return SpeciesIDError.networkFailure(
                    "Could not reach the download host while fetching \(context). Check your connection and tap Retry to keep already-verified parts."
                )
            default:
                return SpeciesIDError.networkFailure(
                    "Download failed for \(context) (\(urlError.localizedDescription)). Tap Retry to resume and keep already-verified parts."
                )
            }
        }
        return SpeciesIDError.networkFailure(
            "Download failed for \(context): \(error.localizedDescription). Tap Retry to resume and keep already-verified parts."
        )
    }

    private nonisolated static func availableDiskBytes(at directoryURL: URL) -> Int64? {
        let values = try? directoryURL.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey
        ])
        if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 {
            return important
        }
        if let standard = values?.volumeAvailableCapacity {
            return Int64(standard)
        }
        if let important = values?.volumeAvailableCapacityForImportantUsage {
            return important
        }
        return nil
    }

    private nonisolated static func isValidCachedZipArtifact(
        targetFileURL: URL,
        markerURL: URL,
        expectedHex: String
    ) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: markerURL.path) else { return false }
        if let markerVals = try? markerURL.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey]),
           markerVals.isSymbolicLink == true || markerVals.isRegularFile != true {
            return false
        }
        guard let markerData = try? Data(contentsOf: markerURL),
              let markerText = String(data: markerData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased(),
              markerText == expectedHex else {
            return false
        }

        let extractedBaseURL = targetFileURL.deletingPathExtension()
        if extractedBaseURL.pathExtension.lowercased() == "mlmodelc" {
            if let extractedVals = try? extractedBaseURL.resourceValues(forKeys: [.isSymbolicLinkKey]),
               extractedVals.isSymbolicLink == true {
                return false
            }
            return Self.isValidCompiledPartDirectory(extractedBaseURL)
        }

        guard fm.fileExists(atPath: extractedBaseURL.path) else {
            return false
        }
        if let extractedVals = try? extractedBaseURL.resourceValues(forKeys: [.isSymbolicLinkKey]),
           extractedVals.isSymbolicLink == true {
            return false
        }
        return true
    }

    private final class ArtifactDownloadProgressDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        private let onProgressBytes: @Sendable (Int64) -> Void
        private let blockedReasonLock = OSAllocatedUnfairLock<String?>(initialState: nil)

        var blockedRedirectReason: String? {
            blockedReasonLock.withLock { $0 }
        }

        init(onProgressBytes: @escaping @Sendable (Int64) -> Void) {
            self.onProgressBytes = onProgressBytes
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            guard let targetURL = request.url else {
                blockedReasonLock.withLock { $0 = "Blocked artifact HTTP redirect with missing target URL." }
                completionHandler(nil)
                return
            }
            do {
                try SpeciesNetworkSecurity.validateHTTPSURL(targetURL)
                completionHandler(request)
            } catch {
                blockedReasonLock.withLock { $0 = "Blocked artifact HTTP redirect: \(error.localizedDescription)" }
                completionHandler(nil)
            }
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
            // File relocation is handled by the async `URLSession.download(for:delegate:)` return value.
        }
    }

    private func downloadAndHashArtifact(
        _ artifact: SpeciesModelPackArtifact,
        to destinationURL: URL,
        stageLabel: String,
        onBytesWritten: @Sendable (Int64) -> Double
    ) async throws -> String {
        try SpeciesNetworkSecurity.validateHTTPSURL(artifact.url)

        let (progressStream, progressContinuation) = AsyncStream<Int64>.makeStream(
            bufferingPolicy: .bufferingNewest(1)
        )
        let delegate = ArtifactDownloadProgressDelegate { written in
            progressContinuation.yield(written)
        }
        let session = self.urlSession
        var request = URLRequest(url: artifact.url)
        request.httpMethod = "GET"
        request.timeoutInterval = 600
        let immutableRequest = request

        let downloadTask = Task<(URL, URLResponse), Error> {
            defer { progressContinuation.finish() }
            return try await session.download(for: immutableRequest, delegate: delegate)
        }

        let (tempURL, response): (URL, URLResponse)
        do {
            (tempURL, response) = try await withTaskCancellationHandler {
                for await written in progressStream {
                    let clamped = onBytesWritten(written)
                    currentStatus = .installing(stage: stageLabel, progress: clamped)
                }
                return try await downloadTask.value
            } onCancel: {
                downloadTask.cancel()
            }
        } catch {
            if let blocked = delegate.blockedRedirectReason {
                throw SpeciesIDError.networkFailure(blocked)
            }
            throw Self.mapNetworkError(error, context: artifact.filename)
        }
        defer { try? FileManager.default.removeItem(at: tempURL) }

        if let blocked = delegate.blockedRedirectReason {
            throw SpeciesIDError.networkFailure(blocked)
        }

        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw Self.mapHTTPStatusError(statusCode: http.statusCode, context: artifact.filename)
        }

        let (fileSize, digestHex) = try await Self.runBlockingIO {
            let fm = FileManager.default
            if fm.fileExists(atPath: destinationURL.path) {
                try fm.removeItem(at: destinationURL)
            }
            do {
                try fm.moveItem(at: tempURL, to: destinationURL)
            } catch {
                try fm.copyItem(at: tempURL, to: destinationURL)
            }
            let attrs = try? fm.attributesOfItem(atPath: destinationURL.path)
            let size = (attrs?[.size] as? NSNumber)?.int64Value
            let hex = try Self.sha256Hex(ofFileAt: destinationURL)
            return (size, hex)
        }

        if let fileSize {
            let clamped = onBytesWritten(fileSize)
            currentStatus = .installing(stage: stageLabel, progress: clamped)
        }
        return digestHex
    }

    /// Pre-scans a `.zip` archive via `/usr/bin/unzip` (Process arg array, zero shell interpolation)
    /// to reject Zip-Slip traversal, absolute paths, backslashes, symlinks, and special files BEFORE
    /// extracting with `/usr/bin/ditto`, then verifies every extracted path stays strictly inside `destinationDirectory`.
    ///
    /// Supports `ditto -c -k --keepParent --norsrc` archives containing trailing-slash directory entries
    /// (such as `part0.mlmodelc/`, `part0.mlmodelc/weights/`, `part0.mlmodelc/analytics/`).
    ///
    /// Args:
    ///   zipURL: Local `.zip` archive URL to validate and extract.
    ///   destinationDirectory: Destination folder into which archive entries are extracted.
    ///
    /// Throws:
    ///   `SpeciesIDError.invalidModelPack` if the archive is empty, contains traversal/symlink/setuid entries, or fails extraction.
    public nonisolated static func extractZipArchiveSafely(
        at zipURL: URL,
        into destinationDirectory: URL
    ) throws {
        // 1. Pre-scan raw entry paths via `/usr/bin/unzip -Z1`.
        let rawPathsOutput = try runProcessCaptureStdout(
            executablePath: "/usr/bin/unzip",
            arguments: ["-Z1", zipURL.path],
            failureContext: "Failed to inspect archive entries for \(zipURL.lastPathComponent)"
        )
        let entryPaths = rawPathsOutput.split(whereSeparator: \.isNewline).map(String.init)
        guard !entryPaths.isEmpty else {
            throw SpeciesIDError.invalidModelPack("Archive \(zipURL.lastPathComponent) contains no entries.")
        }

        let canonicalDestURL = destinationDirectory.resolvingSymlinksInPath()
        let canonicalDestPath = canonicalDestURL.path
        let requiredPrefix = canonicalDestPath.hasSuffix("/") ? canonicalDestPath : canonicalDestPath + "/"

        for rawEntry in entryPaths {
            let cleaned = rawEntry.hasSuffix("/") ? String(rawEntry.dropLast()) : rawEntry
            let validatedRel = try sanitizeRelativePath(cleaned)
            let candidate = canonicalDestURL.appendingPathComponent(validatedRel).standardizedFileURL.path
            guard candidate.hasPrefix(requiredPrefix) else {
                throw SpeciesIDError.invalidModelPack("Archive entry '\(rawEntry)' escapes extraction root.")
            }
        }

        // 2. Pre-scan Unix file mode attributes via `/usr/bin/unzip -Z -s` to block symlinks & special files.
        let metadataOutput = try runProcessCaptureStdout(
            executablePath: "/usr/bin/unzip",
            arguments: ["-Z", "-s", zipURL.path],
            failureContext: "Failed to inspect archive metadata for \(zipURL.lastPathComponent)"
        )
        let metaLines = metadataOutput.split(whereSeparator: \.isNewline).map(String.init)
        // Skip header ("Archive: ...", "Zip file size: ...") and trailing summary ("N files, ...%").
        for line in metaLines {
            if line.hasPrefix("Archive:") || line.hasPrefix("Zip file size:") { continue }
            guard let firstToken = line.split(separator: " ", maxSplits: 1).first else { continue }
            if firstToken.allSatisfy(\.isNumber) && line.hasSuffix("%") { continue }
            let mode = String(firstToken)
            // Entry lines begin with Unix permission strings (e.g. "-rw-r--r--", "drwxr-xr-x", "lrwxr-xr-x").
            guard mode.count >= 4 else { continue }
            if let firstChar = mode.first {
                if firstChar == "l" || firstChar == "b" || firstChar == "c" || firstChar == "p" || firstChar == "s" {
                    throw SpeciesIDError.invalidModelPack("Archive \(zipURL.lastPathComponent) contains disallowed symlink or special file entry.")
                }
            }
            if mode.count == 10 {
                let modeChars = Array(mode)
                let hasSetUIDOrGID = modeChars[3] == "s" || modeChars[3] == "S" || modeChars[6] == "s" || modeChars[6] == "S"
                if hasSetUIDOrGID {
                    throw SpeciesIDError.invalidModelPack("Archive \(zipURL.lastPathComponent) contains disallowed setuid/setgid entry.")
                }
            }
        }

        // 3. Extract validated archive via `/usr/bin/ditto`.
        let dittoProcess = Process()
        dittoProcess.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        dittoProcess.arguments = ["-x", "-k", zipURL.path, destinationDirectory.path]
        let stderrPipe = Pipe()
        dittoProcess.standardError = stderrPipe
        try dittoProcess.run()
        let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        dittoProcess.waitUntilExit()

        guard dittoProcess.terminationStatus == 0 else {
            let errMsg = String(data: errData, encoding: .utf8) ?? "ditto exited with status \(dittoProcess.terminationStatus)"
            throw SpeciesIDError.invalidModelPack("Failed to extract \(zipURL.lastPathComponent): \(errMsg)")
        }

        // 4. Post-extraction verification: ensure zero symlinks exist and all resolved paths remain strictly inside destinationDirectory.
        let fm = FileManager.default
        if let enumerator = fm.enumerator(
            at: destinationDirectory,
            includingPropertiesForKeys: [.isSymbolicLinkKey],
            options: []
        ) {
            for case let extractedURL as URL in enumerator {
                let values = try extractedURL.resourceValues(forKeys: [.isSymbolicLinkKey])
                if values.isSymbolicLink == true {
                    try? fm.removeItem(at: extractedURL)
                    throw SpeciesIDError.invalidModelPack("Extracted archive contained a disallowed symbolic link '\(extractedURL.lastPathComponent)'.")
                }
                let resolvedPath = extractedURL.resolvingSymlinksInPath().path
                guard resolvedPath.hasPrefix(requiredPrefix) else {
                    throw SpeciesIDError.invalidModelPack("Extracted item '\(extractedURL.lastPathComponent)' resolved outside staging directory.")
                }
            }
        }
    }

    private nonisolated static func runProcessCaptureStdout(
        executablePath: String,
        arguments: [String],
        failureContext: String
    ) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        try process.run()

        // Drain stderr asynchronously while reading stdout to prevent >64 KB pipe buffer deadlocks.
        let errLock = OSAllocatedUnfairLock<Data>(initialState: Data())
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            let data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            errLock.withLock { $0 = data }
            group.leave()
        }

        let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        group.wait()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            let errData = errLock.withLock { $0 }
            let errMsg = String(data: errData, encoding: .utf8) ?? "exit status \(process.terminationStatus)"
            throw SpeciesIDError.invalidModelPack("\(failureContext): \(errMsg)")
        }
        return String(data: outData, encoding: .utf8) ?? ""
    }

    /// Atomically replaces `destinationURL` with `stagingURL`, preserving the previous pack on failure.
    private nonisolated static func atomicReplaceDirectory(at destinationURL: URL, with stagingURL: URL) throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: destinationURL.path) {
            try fm.moveItem(at: stagingURL, to: destinationURL)
            return
        }

        do {
            _ = try fm.replaceItemAt(
                destinationURL,
                withItemAt: stagingURL,
                backupItemName: nil,
                options: [.usingNewMetadataOnly]
            )
        } catch {
            // Fallback backup-and-rollback swap if replaceItemAt is unsupported by the underlying volume.
            let backupURL = destinationURL
                .deletingLastPathComponent()
                .appendingPathComponent(".backup-\(UUID().uuidString)", isDirectory: true)
            try fm.moveItem(at: destinationURL, to: backupURL)
            do {
                try fm.moveItem(at: stagingURL, to: destinationURL)
                try? fm.removeItem(at: backupURL)
            } catch {
                try? fm.moveItem(at: backupURL, to: destinationURL)
                throw error
            }
        }
    }

    /// Copies supporting model-pack files (`manifest.json`, `THIRD_PARTY_NOTICES.txt`, species embeddings,
    /// taxonomy metadata, geo-prior, and negative-prompt JSONs) from `sourceDir` into `destinationDir`,
    /// rejecting any symlinks escaping `sourceDir` and skipping `part*.mlmodelc` / `part*.mlpackage` bundles.
    ///
    /// Args:
    ///   sourceDir: Source pack directory.
    ///   destinationDir: Destination directory into which supporting files are copied.
    ///   manifest: Optional decoded `SpeciesModelPackManifest` declaring explicit bank filenames.
    ///
    /// Returns:
    ///   `true` if at least one species embeddings/taxonomy bank artifact was copied.
    ///
    /// Throws:
    ///   `SpeciesIDError` or file I/O errors if validation or copying fails.
    @discardableResult
    public nonisolated static func copySupportingPackFiles(
        from sourceDir: URL,
        to destinationDir: URL,
        manifest: SpeciesModelPackManifest?
    ) throws -> Bool {
        let fm = FileManager.default
        let canonicalSourcePath = sourceDir.resolvingSymlinksInPath().path
        let requiredSourcePrefix = canonicalSourcePath.hasSuffix("/") ? canonicalSourcePath : canonicalSourcePath + "/"

        // Validate any manifest-declared relative paths up front.
        var explicitNames = Set<String>([Self.manifestFilename, Self.thirdPartyNoticesFilename])
        var declaredBankNames = Set<String>()
        for rel in [manifest?.embeddingsFilename, manifest?.taxonomyFilename, manifest?.geoPriorFilename].compactMap({ $0 }) {
            let validatedURL = try SpeciesTaxonomyBank.validatedPackFileURL(relativePath: rel, in: sourceDir)
            explicitNames.insert(validatedURL.lastPathComponent)
            declaredBankNames.insert(validatedURL.lastPathComponent)
        }

        let items = try fm.contentsOfDirectory(at: sourceDir, includingPropertiesForKeys: [.isSymbolicLinkKey])
        let allowedExtensions: Set<String> = ["json", "bin", "fp16", "f32", "sqlite", "db"]
        var copiedTaxonomyOrEmbeddings = false

        for item in items {
            let name = item.lastPathComponent
            if name.hasPrefix("part") && (name.hasSuffix(".mlmodelc") || name.hasSuffix(".mlpackage")) {
                continue
            }
            let ext = item.pathExtension.lowercased()
            let isExplicitManifestFile = explicitNames.contains(name)
            guard allowedExtensions.contains(ext) || isExplicitManifestFile else { continue }

            // Reject symlinks escaping sourceDir.
            let resolvedItemPath = item.resolvingSymlinksInPath().path
            guard resolvedItemPath.hasPrefix(requiredSourcePrefix) else {
                throw SpeciesIDError.invalidModelPack("Supporting file '\(name)' resolves outside model pack directory.")
            }

            let dst = try validatedDescendantURL(relativePath: name, in: destinationDir)
            if fm.fileExists(atPath: dst.path) {
                try fm.removeItem(at: dst)
            }
            try fm.copyItem(at: item, to: dst)

            if name.contains("species") || name.contains("embedding") || name.contains("taxonomy") || declaredBankNames.contains(name) {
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

    private nonisolated static func sanitizeRelativePath(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("/"),
              !trimmed.contains("\\"),
              !trimmed.contains("\0") else {
            throw SpeciesIDError.invalidModelPack("Unsafe artifact filename '\(raw)'.")
        }
        let components = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        for comp in components {
            if comp.isEmpty || comp == "." || comp == ".." {
                throw SpeciesIDError.invalidModelPack("Unsafe traversal component in filename '\(raw)'.")
            }
        }
        return trimmed
    }

    private nonisolated static func validatedDescendantURL(relativePath: String, in rootDir: URL) throws -> URL {
        let sanitized = try sanitizeRelativePath(relativePath)
        let canonicalRootURL = rootDir.resolvingSymlinksInPath()
        let canonicalRoot = canonicalRootURL.path
        let requiredPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"
        let candidate = canonicalRootURL.appendingPathComponent(sanitized)
        let resolvedPath = candidate.resolvingSymlinksInPath().path
        guard resolvedPath.hasPrefix(requiredPrefix) else {
            throw SpeciesIDError.invalidModelPack("Resolved path for '\(relativePath)' escapes pack directory.")
        }
        return candidate
    }

    private nonisolated static func validateSHA256Hex(_ raw: String, filename: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard trimmed.count == 64, trimmed.allSatisfy({ ($0 >= "0" && $0 <= "9") || ($0 >= "a" && $0 <= "f") }) else {
            throw SpeciesIDError.invalidModelPack(
                "Invalid SHA-256 digest for '\(filename)' (expected 64 lowercase hex characters)."
            )
        }
        return trimmed
    }

    private nonisolated static func isValidCompiledPartDirectory(_ partURL: URL) -> Bool {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: partURL.path, isDirectory: &isDir), isDir.boolValue else {
            return false
        }
        let coremlData = partURL.appendingPathComponent("coremldata.bin").path
        let modelMIL = partURL.appendingPathComponent("model.mil").path
        let espressoNet = partURL.appendingPathComponent("model.espresso.net").path
        return fm.fileExists(atPath: coremlData)
            && (fm.fileExists(atPath: modelMIL) || fm.fileExists(atPath: espressoNet))
    }

    private nonisolated static func directoryHasAllCompiledParts(_ directoryURL: URL) -> Bool {
        for k in 0..<BioCLIPNeuralEngineEncoder.partCount {
            let partURL = directoryURL.appendingPathComponent("part\(k).mlmodelc", isDirectory: true)
            if !isValidCompiledPartDirectory(partURL) {
                return false
            }
        }
        return true
    }
}
