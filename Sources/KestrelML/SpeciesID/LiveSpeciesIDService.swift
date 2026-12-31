import CoreGraphics
import Foundation
import KestrelCore
import OSLog

/// Actor holding the lazily loaded 4-part BioCLIP encoder and species embedding bank for the active model pack version.
///
/// Coalesces concurrent `resolveRuntime` calls via `inFlightLoad` so `bootstrap()` pre-warming and an
/// immediate user click on `Identify` never invoke `MLComputePlan.load` / `MLModel(contentsOf:)` concurrently
/// against Apple's `e5rt` Neural Engine bundle cache.
private actor SpeciesRuntimeState {
    private var loadedVersion: String?
    private var encoder: BioCLIPNeuralEngineEncoder?
    private var taxonomyBank: SpeciesTaxonomyBank?
    private var inFlightLoad: (
        version: String,
        task: Task<(encoder: BioCLIPNeuralEngineEncoder, bank: SpeciesTaxonomyBank?), Error>
    )?

    func invalidate() {
        inFlightLoad?.task.cancel()
        inFlightLoad = nil
        loadedVersion = nil
        encoder = nil
        taxonomyBank = nil
    }

    func resolveRuntime(
        for descriptor: InstalledModelPackDescriptor
    ) async throws -> (encoder: BioCLIPNeuralEngineEncoder, bank: SpeciesTaxonomyBank?) {
        if loadedVersion == descriptor.version, let existingEncoder = encoder {
            return (existingEncoder, taxonomyBank)
        }
        if let active = inFlightLoad, active.version == descriptor.version {
            return try await active.task.value
        }

        let directoryURL = descriptor.directoryURL
        let version = descriptor.version
        let loadTask = Task<(encoder: BioCLIPNeuralEngineEncoder, bank: SpeciesTaxonomyBank?), Error> {
            let loadedEncoder = try await BioCLIPNeuralEngineEncoder.load(from: directoryURL)
            let loadedBank = try? SpeciesTaxonomyBank.load(from: directoryURL)
            return (loadedEncoder, loadedBank)
        }
        inFlightLoad = (version: version, task: loadTask)

        do {
            let resolved = try await loadTask.value
            if inFlightLoad?.version == version {
                inFlightLoad = nil
                self.loadedVersion = version
                self.encoder = resolved.encoder
                self.taxonomyBank = resolved.bank
            }
            return resolved
        } catch {
            if inFlightLoad?.version == version {
                inFlightLoad = nil
            }
            throw error
        }
    }
}

/// Production Phase 4 implementation of `SpeciesIDService` combining:
/// 1. 4-part split BioCLIP 2.5 Huge (`ViT-H/14`, FP16) Core ML inference on the Apple Neural Engine
///    (with `MLComputePlan >= 95%` verification and automatic `.cpuAndGPU` fallback).
/// 2. On-demand model pack management (`importLocalModelPack` & SHA-256-verified `downloadModelPack`)
///    and automatic cleanup of superseded `com.apple.e5rt.e5bundlecache` compiled caches.
/// 3. Honest Tier-0 Apple Vision coarse taxonomic grouping (`rank: .classRank` / `.kingdom`) when no pack is installed.
/// 4. Multi-crop extraction, Vision domestic-dog gating, ±2h neighbor GPS recovery (ignoring >24h stale fixes),
///    calibrated geo-prior fusion, sparse/worldwide safeguards, `70%` taxonomic roll-up, and `>= 90%` overconfidence warnings.
/// 5. Strict opt-in online verification (BYO Keychain-backed Candidate-Grounded Vision-LLM & Pl@ntNet v2)
///    over EXIF-stripped `<= 1024px` crops cached by SHA-256 hash.
public final class LiveSpeciesIDService: SpeciesIDService, Sendable {
    private static let logger = Logger(subsystem: "com.nekrutnikolai.kestrel", category: "LiveSpeciesIDService")

    /// macOS Keychain helper for storing and retrieving BYO online verifier API keys.
    public let apiKeyStore: SpeciesAPIKeyStore

    private let packManager: SpeciesModelPackManager
    private let runtimeState: SpeciesRuntimeState
    private let cropExtractor: SpeciesCropExtractor
    private let fusionClassifier: SpeciesFusionClassifier
    private let onlineVerifier: OnlineSpeciesVerifier

    /// Creates a live Phase 4 `SpeciesIDService` instance.
    ///
    /// All parameters have production defaults so `LiveSpeciesIDService()` can be injected directly
    /// into `KestrelServices` with zero configuration, while still supporting isolated directories
    /// and custom HTTP transports in unit tests.
    ///
    /// Args:
    ///   modelsRootURL: Optional root directory for BioCLIP model packs (defaults to `~/Library/Application Support/Kestrel/Models`).
    ///   cachesRootURL: Optional root directory for macOS caches (defaults to `~/Library/Caches`).
    ///   bundleIdentifier: Optional bundle ID for E5 cache cleanup (defaults to `Bundle.main.bundleIdentifier ?? "com.nekrutnikolai.kestrel"`).
    ///   onlineCacheDirectoryURL: Optional directory for SHA-256 cached online verifications.
    ///   keychainServiceName: Keychain service identifier (defaults to `"com.nekrutnikolai.kestrel.species-api-key"`).
    ///   visionLLMConfiguration: Endpoint and model configuration for BYO Vision-LLM requests.
    ///   urlSession: `URLSession` used for model-pack downloads and online verification requests.
    ///   onlineTransport: Optional custom HTTP transport closure for deterministic offline testing.
    public init(
        modelsRootURL: URL? = nil,
        cachesRootURL: URL? = nil,
        bundleIdentifier: String? = nil,
        onlineCacheDirectoryURL: URL? = nil,
        keychainServiceName: String = SpeciesAPIKeyStore.defaultServiceName,
        visionLLMConfiguration: VisionLLMConfiguration = VisionLLMConfiguration(),
        urlSession: URLSession = .shared,
        onlineTransport: OnlineSpeciesVerifier.HTTPTransport? = nil
    ) {
        let store = SpeciesAPIKeyStore(serviceName: keychainServiceName)
        self.apiKeyStore = store
        self.packManager = SpeciesModelPackManager(
            modelsRootURL: modelsRootURL,
            cachesRootURL: cachesRootURL,
            bundleIdentifier: bundleIdentifier,
            urlSession: urlSession
        )
        self.runtimeState = SpeciesRuntimeState()
        self.cropExtractor = SpeciesCropExtractor()
        self.fusionClassifier = SpeciesFusionClassifier()
        self.onlineVerifier = OnlineSpeciesVerifier(
            keyStore: store,
            llmConfig: visionLLMConfiguration,
            cacheDirectoryURL: onlineCacheDirectoryURL,
            urlSession: urlSession,
            transport: onlineTransport
        )
    }

    /// Returns the current installation and readiness status of the offline BioCLIP 2.5 model pack.
    ///
    /// Returns:
    ///   Current `ModelPackStatus` (`.notInstalled`, `.installing`, `.ready`, or `.failed`).
    public func modelPackStatus() async -> ModelPackStatus {
        await packManager.status()
    }

    /// Links or imports an offline BioCLIP 2.5 model pack from a local directory, compiling `.mlpackage`
    /// parts only if needed, verifying `MLComputePlan` ANE placement, cleaning up superseded E5 caches, and activating the pack.
    ///
    /// Note:
    ///   Pre-compiled `part0..part3.mlmodelc` folders are linked in-place with zero disk copy (`copyFiles == false`).
    ///
    /// Args:
    ///   directoryURL: Local directory containing `part0..part3.mlmodelc` (or `.mlpackage`) and species bank files.
    ///
    /// Returns:
    ///   Updated `ModelPackStatus.ready(version:aneOpFraction:storagePath:)`.
    ///
    /// Throws:
    ///   `SpeciesIDError` if required parts are missing or invalid.
    public func importLocalModelPack(from directoryURL: URL) async throws -> ModelPackStatus {
        let status = try await packManager.importLocalModelPack(from: directoryURL)
        await runtimeState.invalidate()
        return status
    }

    /// Downloads and SHA-256-verifies a versioned BioCLIP 2.5 model pack from a JSON manifest URL,
    /// cleans up superseded E5 caches, and activates the pack.
    ///
    /// Args:
    ///   manifestURL: URL pointing to a `SpeciesModelPackManifest` JSON file.
    ///   onProgress: Progress callback receiving values in `[0.0, 1.0]`.
    ///
    /// Returns:
    ///   Updated `ModelPackStatus.ready(version:aneOpFraction:storagePath:)`.
    ///
    /// Throws:
    ///   `SpeciesIDError` on network, checksum, or packaging errors.
    public func downloadModelPack(
        from manifestURL: URL,
        onProgress: @Sendable (Double) -> Void
    ) async throws -> ModelPackStatus {
        let status = try await packManager.downloadModelPack(from: manifestURL, onProgress: onProgress)
        await runtimeState.invalidate()
        return status
    }

    /// Identifies wildlife offline for `asset` using `preview` and optional temporal `neighborAssets`.
    ///
    /// When the 4-part BioCLIP 2.5 model pack and species bank are installed:
    /// - Extracts whole + center + up to 4 foreground/saliency crops (`margin = 0.15`).
    /// - Encodes crops on ANE (or `.cpuAndGPU` fallback if `MLComputePlan < 95%`).
    /// - Recovers missing GPS from `neighborAssets` within `±2 hours` (ignoring `>24h` stale fixes).
    /// - Applies Vision domestic-dog gating, calibrated geo-prior fusion, sparse/worldwide guards,
    ///   `70%` taxonomic roll-up, and `>= 90%` overconfidence warnings.
    ///
    /// When no BioCLIP 2.5 pack is installed yet, returns an honest Tier-0 Apple Vision coarse
    /// taxonomic group (`rank: .classRank` or `.kingdom`) prompting the user to install/import the pack.
    ///
    /// Args:
    ///   asset: Target photo asset with EXIF/GPS metadata.
    ///   preview: Decoded preview `CGImage` for crop extraction and ANE inference.
    ///   neighborAssets: Neighboring assets from the same shoot for ±2h GPS recovery.
    ///
    /// Returns:
    ///   Calibrated `SpeciesPrediction`.
    ///
    /// Throws:
    ///   `SpeciesIDError` if an installed model pack fails to execute inference.
    public func identifySpecies(
        for asset: PhotoAsset,
        preview: CGImage,
        neighborAssets: [PhotoAsset]
    ) async throws -> SpeciesPrediction {
        let packManager = self.packManager
        let runtimeState = self.runtimeState
        let cropExtractor = self.cropExtractor
        let fusionClassifier = self.fusionClassifier

        // Always execute Vision saliency/mask requests, 80 MB taxonomy bank loading, Core ML ANE inference,
        // and 36,059-species Accelerate matrix scoring off `@MainActor` so the UI stays 120Hz responsive.
        return try await Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let resolvedLocation = SpeciesCropExtractor.resolveEffectiveLocation(
                for: asset,
                neighborAssets: neighborAssets
            )

            guard let installedPack = await packManager.currentInstalledPack() else {
                let combinedVision = cropExtractor.extractAllSignalsAndBoxes(in: preview)
                try Task.checkCancellation()
                let primaryTightBox = combinedVision.crops.compactMap(\.tightSubjectBox).first
                return SpeciesCropExtractor.makeTier0FallbackPrediction(
                    signals: combinedVision.signals,
                    location: resolvedLocation,
                    subjectBoundingBox: primaryTightBox
                )
            }

            let (encoder, optionalBank) = try await runtimeState.resolveRuntime(for: installedPack)
            try Task.checkCancellation()

            guard let bank = optionalBank else {
                let combinedVision = cropExtractor.extractAllSignalsAndBoxes(in: preview)
                try Task.checkCancellation()
                let primaryTightBox = combinedVision.crops.compactMap(\.tightSubjectBox).first
                let fallback = SpeciesCropExtractor.makeTier0FallbackPrediction(
                    signals: combinedVision.signals,
                    location: resolvedLocation,
                    subjectBoundingBox: primaryTightBox
                )
                return SpeciesPrediction(
                    primary: fallback.primary,
                    alternatives: fallback.alternatives,
                    hasOverconfidenceWarning: false,
                    isOutOfRangeOrCaptiveWarning: false,
                    diagnosticNote: "BioCLIP 2.5 encoder is loaded (\(installedPack.version)), but no species taxonomy/embeddings bank file (`species_bank.json` or `species_taxonomy.json` + `species_embeddings.fp16`) was found in \(installedPack.directoryPath). Run `uv run docs/research/species-id/code/build_kestrel_pack.py \"\(installedPack.directoryPath)\"` to generate the offline species bank. Showing Tier-0 Apple Vision coarse group.",
                    isOnlineVerified: false,
                    subjectBoundingBox: fallback.subjectBoundingBox
                )
            }

            let combinedVision = cropExtractor.extractAllSignalsAndBoxes(in: preview)
            try Task.checkCancellation()
            let encoderSummary = encoder.computeSummary

            // 1-Crop Non-Wildlife Fast Gate: for obvious non-wildlife frames (no biological Vision hints
            // and either strong non-wildlife labels or no detected subject boxes), encode ONLY the whole
            // frame (`crops[0]`, ~68 ms) first. If negative prompts are within 0.05 of the best species,
            // exit immediately without running crops `1..<N`; otherwise encode only the remaining crops.
            let hasAnyBiologicalVisionHint = combinedVision.signals.labels.contains { item in
                item.confidence >= 0.12 && (
                    item.identifier.contains("animal") ||
                    item.identifier.contains("bird") ||
                    item.identifier.contains("mammal") ||
                    item.identifier.contains("insect") ||
                    item.identifier.contains("reptile") ||
                    item.identifier.contains("amphibian") ||
                    item.identifier.contains("fish") ||
                    item.identifier.contains("wildlife") ||
                    item.identifier.contains("plant") ||
                    item.identifier.contains("flower") ||
                    item.identifier.contains("tree") ||
                    item.identifier.contains("flora") ||
                    item.identifier.contains("fungus") ||
                    item.identifier.contains("mushroom")
                )
            }

            let isFastNonWildlifeCandidate =
                (combinedVision.signals.isLikelyNonWildlife && !hasAnyBiologicalVisionHint) ||
                (combinedVision.foregroundBoxes.isEmpty && combinedVision.saliencyBoxes.isEmpty && !hasAnyBiologicalVisionHint)

            let embeddings: [[Float]]
            if isFastNonWildlifeCandidate, let firstCrop = combinedVision.crops.first {
                let firstEmbedding = try await encoder.encode(cgImage: firstCrop.image)
                try Task.checkCancellation()
                let singleSims = try bank.aggregateMultiCropSimilarities(for: [firstEmbedding])
                let negSim = bank.maxNegativePromptSimilarity(for: [firstEmbedding])
                if let negSim, let worldMax = singleSims.max(), Double(worldMax - negSim) < 0.05 {
                    return fusionClassifier.classify(
                        aggregatedSimilarities: singleSims,
                        maxNegativePromptSimilarity: negSim,
                        bank: bank,
                        location: resolvedLocation,
                        visionSignals: combinedVision.signals,
                        encoderDiagnostic: encoderSummary.diagnosticMessage
                    )
                }

                let remainingImages = combinedVision.crops.dropFirst().map(\.image)
                if remainingImages.isEmpty {
                    embeddings = [firstEmbedding]
                } else {
                    let restEmbeddings = try await encoder.encodeBatch(remainingImages)
                    try Task.checkCancellation()
                    embeddings = [firstEmbedding] + restEmbeddings
                }
            } else {
                embeddings = try await encoder.encodeBatch(combinedVision.crops.map(\.image))
                try Task.checkCancellation()
            }

            return try fusionClassifier.classify(
                cropEmbeddings: embeddings,
                bank: bank,
                location: resolvedLocation,
                visionSignals: combinedVision.signals,
                encoderDiagnostic: encoderSummary.diagnosticMessage,
                extractedCrops: combinedVision.crops
            )
        }.value
    }

    /// Runs strict opt-in online verification using an EXIF-stripped `<= 1024px` JPEG crop
    /// cached by SHA-256 crop hash.
    ///
    /// Args:
    ///   asset: Source photo asset (only non-stale coarsened `0.1°` lat/lon + month are sent if `includeCoarseLocation == true`).
    ///   crop: Subject crop `CGImage` to downscale and strip.
    ///   offlinePrediction: Offline prediction supplying Top-5 candidate context for Vision-LLM tie-breaking.
    ///   provider: Online verification provider (`.visionLLM` or `.plantNet`).
    ///   apiKey: BYO API key (falls back to `apiKeyStore` in macOS Keychain when empty).
    ///   includeCoarseLocation: Whether to include coarsened `0.1°` (~10 km) coordinates + month.
    ///
    /// Returns:
    ///   Online-verified `SpeciesPrediction` (`isOnlineVerified == true`).
    ///
    /// Throws:
    ///   `SpeciesIDError` on missing API key, network failure, or invalid provider response.
    public func verifyOnline(
        asset: PhotoAsset,
        crop: CGImage,
        offlinePrediction: SpeciesPrediction,
        provider: OnlineVerifierKind,
        apiKey: String,
        includeCoarseLocation: Bool
    ) async throws -> SpeciesPrediction {
        let subjectCrop = extractPrimarySubjectCrop(from: crop)
        return try await onlineVerifier.verifyOnline(
            asset: asset,
            crop: subjectCrop,
            offlinePrediction: offlinePrediction,
            provider: provider,
            apiKey: apiKey,
            includeCoarseLocation: includeCoarseLocation
        )
    }

    /// Loads the stored BYO API key for `provider` from macOS Keychain.
    ///
    /// Args:
    ///   provider: Online verification provider (`OnlineVerifierKind`).
    ///
    /// Returns:
    ///   Stored non-empty API key string, or `nil` if absent or unreadable.
    public func loadAPIKey(for provider: OnlineVerifierKind) -> String? {
        do {
            guard let stored = try apiKeyStore.readAPIKey(for: provider) else { return nil }
            let trimmed = stored.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        } catch {
            Self.logger.warning(
                "Failed reading API key for \(provider.rawValue, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
            return nil
        }
    }

    /// Saves, updates, or deletes a BYO API key for `provider` in macOS Keychain.
    ///
    /// Passing `nil` or a whitespace-only string removes any stored Keychain entry for `provider`.
    ///
    /// Args:
    ///   apiKey: Secret BYO API key string to persist, or `nil`/empty to delete.
    ///   provider: Online verification provider (`OnlineVerifierKind`).
    ///
    /// Throws:
    ///   `SpeciesIDError.keychainError` if the Keychain write or deletion fails.
    public func saveAPIKey(_ apiKey: String?, for provider: OnlineVerifierKind) throws {
        let trimmed = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            try apiKeyStore.deleteAPIKey(for: provider)
        } else {
            try apiKeyStore.saveAPIKey(trimmed, for: provider)
        }
    }

    /// Extracts fast (`~2 ms` on ANE) coarse Apple Vision biological and scene tags off `@MainActor`
    /// so `PhotoSearchEngine` can match queries like `"bird"`, `"plant"`, `"animal"`, `"flower"`,
    /// `"dog"`, or `"mountain"` immediately before full BioCLIP species inference runs.
    ///
    /// Args:
    ///   preview: Tier 1 preview `CGImage` to classify with `VNClassifyImageRequest`.
    ///
    /// Returns:
    ///   Deduplicated lowercase Vision scene identifiers (`confidence >= 0.10`, up to `12` primary labels)
    ///   plus canonical biological rollup aliases (`"bird"`, `"plant"`, `"animal"`).
    public func extractCoarseSceneTags(from preview: CGImage) async -> [String] {
        let cropExtractor = self.cropExtractor
        return await Task.detached(priority: .utility) {
            if Task.isCancelled { return [] }
            let signals = cropExtractor.analyzeVisionSignals(in: preview)
            return Self.buildCoarseSceneTags(from: signals.labels)
        }.value
    }

    /// Detects the primary wildlife subject bounding box in `preview` off `@MainActor` using a single
    /// Apple Vision foreground-instance + objectness-saliency pass (`~8–12 ms` on ANE).
    ///
    /// Args:
    ///   preview: Preview `CGImage` to analyze.
    ///
    /// Returns:
    ///   Top-left normalized `[0, 1]` bounding box for the primary detected subject, or `nil` if cancelled.
    public func detectPrimarySubjectBox(in preview: CGImage) async -> NormalizedBoundingBox? {
        let cropExtractor = self.cropExtractor
        return await Task.detached(priority: .userInitiated) {
            if Task.isCancelled { return nil }
            return cropExtractor.detectPrimarySubjectBoundingBox(in: preview)
        }.value
    }

    private static let excludedBoilerplateVisionLabels: Set<String> = [
        "no_person", "nobody"
    ]

    private static let birdRollupFragments: [String] = [
        "bird", "avian", "aves", "waterfowl", "raptor", "poultry", "seabird", "songbird", "shorebird",
        "owl", "hawk", "eagle", "falcon", "duck", "goose", "swan", "gull", "heron", "egret",
        "sparrow", "finch", "warbler", "hummingbird", "woodpecker", "crow", "raven", "jay",
        "pelican", "cormorant", "parrot", "pigeon", "dove", "kingfisher"
    ]

    private static let plantRollupFragments: [String] = [
        "plant", "flower", "tree", "flora", "cactus", "succulent", "leaf", "foliage", "forest",
        "woods", "blossom", "bloom", "wildflower", "fern", "moss", "shrub", "herb", "grass",
        "vegetation", "conifer", "pine", "oak", "palm", "botanical"
    ]

    private static let faunaRollupFragments: [String] = [
        "animal", "wildlife", "fauna", "bird", "avian", "aves", "waterfowl", "raptor",
        "mammal", "canine", "feline", "dog", "puppy", "cat", "wolf", "fox", "coyote",
        "deer", "elk", "moose", "bear", "squirrel", "rabbit", "hare", "rodent", "ungulate",
        "horse", "bison", "seal", "whale", "dolphin", "otter", "primate", "monkey", "bat",
        "reptile", "lizard", "snake", "turtle", "tortoise", "gecko", "iguana", "crocodile", "alligator",
        "amphibian", "frog", "toad", "salamander", "newt",
        "fish", "shark", "trout", "salmon",
        "insect", "arthropod", "butterfly", "moth", "bee", "wasp", "ant", "beetle", "dragonfly", "damselfly", "bug",
        "spider", "arachnid", "scorpion", "mollusk", "snail", "crab", "crustacean",
        "marine_invertebrates", "marine_life"
    ]

    /// Builds up to 12 confident lowercase Vision identifiers plus canonical `"bird"`, `"plant"`, and `"animal"` rollups.
    ///
    /// Args:
    ///   labels: Sorted `SceneClassification` observations from `VNClassifyImageRequest`.
    ///
    /// Returns:
    ///   Ordered, deduplicated array of lowercase scene/subject tags.
    internal static func buildCoarseSceneTags(from labels: [SceneClassification]) -> [String] {
        var tags: [String] = []
        var seen = Set<String>()

        let confidentLabels = labels.compactMap { item -> String? in
            guard item.confidence >= 0.10 else { return nil }
            let id = item.identifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !id.isEmpty, !excludedBoilerplateVisionLabels.contains(id) else { return nil }
            return id
        }

        for id in confidentLabels {
            if seen.insert(id).inserted {
                tags.append(id)
                if tags.count >= 12 { break }
            }
        }

        let matchesBird = confidentLabels.contains { id in
            birdRollupFragments.contains { Self.identifier(id, matchesConcept: $0) }
        }
        let matchesPlant = confidentLabels.contains { id in
            plantRollupFragments.contains { Self.identifier(id, matchesConcept: $0) }
        }
        let matchesAnimal = matchesBird || confidentLabels.contains { id in
            faunaRollupFragments.contains { Self.identifier(id, matchesConcept: $0) }
        }

        if matchesBird, seen.insert("bird").inserted {
            tags.append("bird")
        }
        if matchesPlant, seen.insert("plant").inserted {
            tags.append("plant")
        }
        if matchesAnimal, seen.insert("animal").inserted {
            tags.append("animal")
        }

        return tags
    }

    private static func identifier(_ identifier: String, matchesConcept concept: String) -> Bool {
        if identifier == concept { return true }
        if concept.count >= 4, identifier.contains(concept) { return true }
        let tokens = identifier.split(separator: "_")
        return tokens.contains { $0 == Substring(concept) }
    }

    // MARK: - Operational Helpers

    /// Extracts the tightest foreground/saliency subject crop from `preview` for opt-in online verification.
    ///
    /// Args:
    ///   preview: Full-frame preview `CGImage`.
    ///
    /// Returns:
    ///   Subject crop `CGImage`.
    public func extractPrimarySubjectCrop(from preview: CGImage) -> CGImage {
        cropExtractor.extractPrimarySubjectCrop(from: preview)
    }

    /// Manually triggers cleanup of superseded compiled Apple E5 caches in `com.apple.e5rt.e5bundlecache`.
    ///
    /// Returns:
    ///   `E5CacheCleanupResult` detailing reclaimed space.
    @discardableResult
    public func cleanupSupersededE5Caches() async -> E5CacheCleanupResult {
        await packManager.cleanupSupersededE5Caches()
    }

    /// Reports current disk usage of installed BioCLIP weights and macOS E5 compiled caches.
    ///
    /// Returns:
    ///   Tuple `(weightsBytes, e5CacheBytes)` for display in Settings → Wildlife ID.
    public func diskFootprintBytes() async -> (weightsBytes: Int64, e5CacheBytes: Int64) {
        await packManager.diskFootprintBytes()
    }

    /// Clears cached online verification responses from memory and disk.
    public func clearOnlineVerificationCache() async {
        await onlineVerifier.clearCache()
    }

    /// Unloads idle BioCLIP 2.5 Core ML model parts and the 36k-taxon embedding matrix under Unified Memory pressure.
    ///
    /// Subsequent calls to `identifySpecies(for:preview:neighborAssets:)` lazily reload the active pack on demand,
    /// preserving responsive desktop memory headroom per Apple's Human Interface Guidelines
    /// (https://developer.apple.com/design/human-interface-guidelines).
    public func purgeIdleRuntime() async {
        await runtimeState.invalidate()
    }
}
