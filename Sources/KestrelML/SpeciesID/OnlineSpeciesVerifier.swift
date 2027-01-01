import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import KestrelCore
import OSLog
import Security
import UniformTypeIdentifiers

/// macOS Keychain helper storing user-supplied BYO API keys for strict opt-in online species verification (ADR-005).
///
/// Keys are stored strictly on-device under service `"com.nekrutnikolai.kestrel.species-api-key"`
/// with `kSecAttrAccessibleWhenUnlockedThisDeviceOnly` so keys are never synced unencrypted or written to disk sidecars.
public struct SpeciesAPIKeyStore: Sendable {
    /// Canonical macOS Keychain service identifier for Kestrel species verification API keys.
    public static let defaultServiceName: String = "com.nekrutnikolai.kestrel.species-api-key"

    /// Keychain `kSecAttrService` scope.
    public let serviceName: String

    /// Creates a macOS Keychain store for BYO species verifier API keys.
    ///
    /// Args:
    ///   serviceName: Keychain service string (defaults to `"com.nekrutnikolai.kestrel.species-api-key"`).
    public init(serviceName: String = defaultServiceName) {
        self.serviceName = serviceName
    }

    /// Saves or updates an API key in the macOS Keychain for the specified verifier provider.
    ///
    /// Args:
    ///   apiKey: Secret BYO API key string (trimmed of surrounding whitespace).
    ///   provider: Online verification provider (`OnlineVerifierKind`).
    ///
    /// Throws:
    ///   `SpeciesIDError.keychainError` if `SecItemAdd` / `SecItemUpdate` fails.
    public func saveAPIKey(_ apiKey: String, for provider: OnlineVerifierKind) throws {
        try saveAPIKey(apiKey, account: Self.accountName(for: provider))
    }

    /// Saves or updates an API key under a custom Keychain account name.
    ///
    /// Args:
    ///   apiKey: Secret API key string.
    ///   account: Keychain account identifier.
    ///
    /// Throws:
    ///   `SpeciesIDError.keychainError` if the Keychain write fails.
    public func saveAPIKey(_ apiKey: String, account: String) throws {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let keyData = trimmed.data(using: .utf8) else {
            throw SpeciesIDError.keychainError(status: errSecParam, operation: "encode UTF-8 API key")
        }

        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true
        ]

        let updateAttributes: [String: Any] = [
            kSecValueData as String: keyData,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]

        let updateStatus = SecItemUpdate(baseQuery as CFDictionary, updateAttributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }

        if updateStatus == errSecItemNotFound {
            var addQuery = baseQuery
            addQuery[kSecValueData as String] = keyData
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw SpeciesIDError.keychainError(status: addStatus, operation: "SecItemAdd")
            }
            return
        }

        throw SpeciesIDError.keychainError(status: updateStatus, operation: "SecItemUpdate")
    }

    /// Reads the stored BYO API key for `provider` from macOS Keychain.
    ///
    /// Args:
    ///   provider: Online verification provider.
    ///
    /// Returns:
    ///   Stored API key string, or `nil` if no key is saved.
    ///
    /// Throws:
    ///   `SpeciesIDError.keychainError` for unexpected Keychain failures other than `errSecItemNotFound`.
    public func readAPIKey(for provider: OnlineVerifierKind) throws -> String? {
        try readAPIKey(account: Self.accountName(for: provider))
    }

    /// Reads the stored API key for a custom Keychain account name.
    ///
    /// Args:
    ///   account: Keychain account identifier.
    ///
    /// Returns:
    ///   Stored API key string, or `nil` if not found.
    ///
    /// Throws:
    ///   `SpeciesIDError.keychainError` if `SecItemCopyMatching` fails unexpectedly.
    public func readAPIKey(account: String) throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess, let data = item as? Data else {
            throw SpeciesIDError.keychainError(status: status, operation: "SecItemCopyMatching")
        }
        return String(data: data, encoding: .utf8)
    }

    /// Deletes a stored BYO API key from macOS Keychain.
    ///
    /// Args:
    ///   provider: Online verification provider whose key should be removed.
    ///
    /// Throws:
    ///   `SpeciesIDError.keychainError` if deletion fails with a status other than `errSecItemNotFound`.
    public func deleteAPIKey(for provider: OnlineVerifierKind) throws {
        try deleteAPIKey(account: Self.accountName(for: provider))
    }

    /// Deletes a stored API key by Keychain account name.
    ///
    /// Args:
    ///   account: Keychain account identifier.
    ///
    /// Throws:
    ///   `SpeciesIDError.keychainError` on Keychain deletion failure.
    public func deleteAPIKey(account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw SpeciesIDError.keychainError(status: status, operation: "SecItemDelete")
        }
    }

    /// Returns a stable Keychain account key for a given `OnlineVerifierKind`.
    ///
    /// Args:
    ///   provider: Online verification provider.
    ///
    /// Returns:
    ///   Deterministic Keychain account string.
    public static func accountName(for provider: OnlineVerifierKind) -> String {
        switch provider {
        case .visionLLM: return "vision-llm"
        case .plantNet: return "plantnet-v2"
        }
    }
}

/// Privacy-preserving, EXIF-stripped `<= 1024px` JPEG payload generated in memory for opt-in online verification.
public struct StrippedCropPayload: Hashable, Sendable {
    /// EXIF-stripped JPEG bytes (zero camera serials, zero raw GPS, zero MakerNotes).
    public let jpegData: Data
    /// Lowercase hexadecimal SHA-256 hash of `jpegData` used for deterministic result caching.
    public let sha256Hash: String
    /// Encoded image width in pixels (`<= 1024`).
    public let width: Int
    /// Encoded image height in pixels (`<= 1024`).
    public let height: Int

    /// Creates a stripped JPEG payload record.
    ///
    /// Args:
    ///   jpegData: EXIF-stripped JPEG data.
    ///   sha256Hash: Lowercase SHA-256 hex digest of `jpegData`.
    ///   width: Output pixel width.
    ///   height: Output pixel height.
    public init(jpegData: Data, sha256Hash: String, width: Int, height: Int) {
        self.jpegData = jpegData
        self.sha256Hash = sha256Hash
        self.width = width
        self.height = height
    }
}

/// Coarsened (`0.1°` ≈ 10 km) geographic and seasonal context attached only when `includeCoarseLocation == true`.
public struct CoarseLocationContext: Hashable, Codable, Sendable {
    public let roundedLatitude: Double
    public let roundedLongitude: Double
    public let captureMonth: Int?

    /// Creates a coarsened location context rounded strictly to `0.1°` (~10 km).
    ///
    /// Args:
    ///   latitude: Raw WGS-84 latitude in degrees.
    ///   longitude: Raw WGS-84 longitude in degrees.
    ///   captureDate: Optional capture timestamp (only the month `1...12` is retained).
    public init(latitude: Double, longitude: Double, captureDate: Date?) {
        self.roundedLatitude = (latitude * 10.0).rounded() / 10.0
        self.roundedLongitude = (longitude * 10.0).rounded() / 10.0
        if let captureDate {
            var utcCalendar = Calendar(identifier: .gregorian)
            utcCalendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
            self.captureMonth = utcCalendar.component(.month, from: captureDate)
        } else {
            self.captureMonth = nil
        }
    }

    /// Stable cache-key suffix representing this coarse region and month.
    public var cacheKeyFragment: String {
        let monthStr = captureMonth.map(String.init) ?? "none"
        return String(format: "%.1f_%.1f_m%@", roundedLatitude, roundedLongitude, monthStr)
    }

    /// Human-readable summary suitable for a Vision-LLM prompt (never exposes raw GPS).
    public var promptDescription: String {
        let latDir = roundedLatitude >= 0 ? "N" : "S"
        let lonDir = roundedLongitude >= 0 ? "E" : "W"
        let base = String(format: "%.1f°%@, %.1f°%@ (~10 km grid)", abs(roundedLatitude), latDir, abs(roundedLongitude), lonDir)
        if let month = captureMonth {
            return "\(base), month \(month)/12"
        }
        return base
    }
}

/// Encodes `CGImage` crops to EXIF-stripped `<= 1024px` in-memory JPEG payloads with SHA-256 digests.
public enum PrivacyPreservingCropEncoder {
    /// Maximum pixel dimension allowed for outbound online verification crops (`1024px`).
    public static let maxEdgePixels: Int = 1024

    /// Downscales `cgImage` to `<= maxEdge` pixels on its longest edge, re-renders into a fresh sRGB buffer,
    /// encodes as EXIF-stripped JPEG in memory, and computes its SHA-256 hash.
    ///
    /// Args:
    ///   cgImage: Source crop image.
    ///   maxEdge: Maximum output width/height in pixels (clamped to `<= 1024`).
    ///   compressionQuality: JPEG compression quality in `[0.5, 0.95]` (default `0.85`).
    ///
    /// Returns:
    ///   `StrippedCropPayload` containing zero-EXIF JPEG bytes and SHA-256 digest.
    ///
    /// Throws:
    ///   `SpeciesIDError.imagePreprocessingFailed` if resizing or JPEG encoding fails.
    public static func encodeStrippedJPEG(
        from cgImage: CGImage,
        maxEdge: Int = maxEdgePixels,
        compressionQuality: Double = 0.85
    ) throws -> StrippedCropPayload {
        let cappedMaxEdge = max(64, min(maxEdge, maxEdgePixels))
        let srcW = cgImage.width
        let srcH = cgImage.height
        guard srcW > 0, srcH > 0 else {
            throw SpeciesIDError.imagePreprocessingFailed("Cannot encode empty CGImage for online verification.")
        }

        let scale = min(1.0, Double(cappedMaxEdge) / Double(max(srcW, srcH)))
        let dstW = max(1, Int((Double(srcW) * scale).rounded()))
        let dstH = max(1, Int((Double(srcH) * scale).rounded()))

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        guard let context = CGContext(
            data: nil,
            width: dstW,
            height: dstH,
            bitsPerComponent: 8,
            bytesPerRow: dstW * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            throw SpeciesIDError.imagePreprocessingFailed("Failed to allocate sRGB resize context.")
        }

        context.interpolationQuality = .high
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: dstW, height: dstH))
        guard let resized = context.makeImage() else {
            throw SpeciesIDError.imagePreprocessingFailed("Failed to materialize downscaled CGImage.")
        }

        let mutableData = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            mutableData as CFMutableData,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            throw SpeciesIDError.imagePreprocessingFailed("Failed to create in-memory JPEG CGImageDestination.")
        }

        // Explicitly strip EXIF, GPS, TIFF, IPTC, and MakerNote dictionaries; write only compression quality.
        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: max(0.5, min(0.95, compressionQuality)),
            kCGImageDestinationOptimizeColorForSharing: true,
            kCGImagePropertyExifDictionary: kCFNull as Any,
            kCGImagePropertyGPSDictionary: kCFNull as Any,
            kCGImagePropertyTIFFDictionary: kCFNull as Any,
            kCGImagePropertyIPTCDictionary: kCFNull as Any
        ]
        CGImageDestinationAddImage(destination, resized, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw SpeciesIDError.imagePreprocessingFailed("Failed to finalize EXIF-stripped JPEG.")
        }

        let data = mutableData as Data
        let digest = SHA256.hash(data: data)
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return StrippedCropPayload(jpegData: data, sha256Hash: hex, width: dstW, height: dstH)
    }
}

/// Configuration for the Candidate-Grounded Vision-LLM REST client (OpenAI-compatible or Google Gemini).
public struct VisionLLMConfiguration: Hashable, Sendable {
    /// OpenAI-compatible chat completions endpoint URL (used for `sk-` keys or custom gateways).
    public let openAICompatibleEndpoint: URL
    /// OpenAI-compatible vision model identifier (defaults to `"gpt-4.1-mini"`).
    public let openAIModel: String
    /// Google Gemini REST model identifier (used when API key starts with `"AIza"`, defaults to `"gemini-2.5-flash"`).
    public let geminiModel: String

    /// Creates a Vision-LLM endpoint configuration.
    ///
    /// Args:
    ///   openAICompatibleEndpoint: OpenAI-compatible `/chat/completions` URL.
    ///   openAIModel: Model ID sent in OpenAI-compatible JSON requests.
    ///   geminiModel: Gemini model ID sent when a Gemini (`AIza...`) key is supplied.
    public init(
        openAICompatibleEndpoint: URL = URL(string: "https://api.openai.com/v1/chat/completions")!,
        openAIModel: String = "gpt-4.1-mini",
        geminiModel: String = "gemini-2.5-flash"
    ) {
        self.openAICompatibleEndpoint = openAICompatibleEndpoint
        self.openAIModel = openAIModel
        self.geminiModel = geminiModel
    }
}

/// Strict opt-in online species verifier implementing ADR-005 privacy guarantees:
/// - Never runs automatically in the background; invoked only on explicit user action.
/// - Downscales crop to `<= 1024px` EXIF-stripped JPEG in memory (zero camera serials, zero raw GPS).
/// - Attaches only coarsened `0.1°` (~10 km) coordinates + month if `includeCoarseLocation == true`.
/// - Supports **Candidate-Grounded Vision-LLM** (OpenAI-compatible & Gemini REST JSON prompt passing Top-5 offline candidates)
///   and **Pl@ntNet v2 REST API** for flora.
/// - Caches verified results locally by SHA-256 crop hash so repeated checks require zero network traffic.
public actor OnlineSpeciesVerifier {
    private static let logger = Logger(subsystem: "com.nekrutnikolai.kestrel", category: "OnlineSpeciesVerifier")

    /// Pluggable async HTTP transport closure for testability (defaults to hardened redirect-blocking `URLSession`).
    public typealias HTTPTransport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    private let keyStore: SpeciesAPIKeyStore
    private let llmConfig: VisionLLMConfiguration
    private let cacheDirectoryURL: URL?
    private let transport: HTTPTransport
    private var memoryCache: [String: SpeciesPrediction] = [:]

    /// Creates an opt-in online species verifier.
    ///
    /// Args:
    ///   keyStore: Keychain store used as fallback when `apiKey` parameter is empty.
    ///   llmConfig: Endpoint and model settings for OpenAI-compatible / Gemini Vision-LLM calls.
    ///   cacheDirectoryURL: Optional directory for persisting SHA-256 cached results (defaults to `~/Library/Application Support/Kestrel/SpeciesOnlineCache`).
    ///   urlSession: Optional `URLSession` used for outbound HTTPS requests when `transport` is omitted (defaults to a hardened ephemeral session with timeouts).
    ///   transport: Optional custom HTTP transport closure for offline/unit testing.
    public init(
        keyStore: SpeciesAPIKeyStore = SpeciesAPIKeyStore(),
        llmConfig: VisionLLMConfiguration = VisionLLMConfiguration(),
        cacheDirectoryURL: URL? = nil,
        urlSession: URLSession? = nil,
        transport: HTTPTransport? = nil
    ) {
        self.keyStore = keyStore
        self.llmConfig = llmConfig
        if let cacheDirectoryURL {
            self.cacheDirectoryURL = cacheDirectoryURL
        } else {
            let fm = FileManager.default
            let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
            self.cacheDirectoryURL = appSupport
                .appendingPathComponent("Kestrel", isDirectory: true)
                .appendingPathComponent("SpeciesOnlineCache", isDirectory: true)
        }
        let resolvedSession = urlSession ?? SpeciesNetworkSecurity.makeHardenedSession(
            requestTimeout: 30,
            resourceTimeout: 60
        )
        self.transport = transport ?? { request in
            let redirectGuard = SpeciesNetworkSecurity.RedirectBlockingDelegate()
            let (data, response) = try await resolvedSession.data(for: request, delegate: redirectGuard)
            if let blocked = redirectGuard.blockedRedirectReason {
                throw SpeciesIDError.networkFailure(blocked)
            }
            return (data, response)
        }
    }

    /// Verifies an offline prediction online using an EXIF-stripped `<= 1024px` JPEG crop,
    /// caching results locally by SHA-256 crop hash.
    ///
    /// Args:
    ///   asset: Photo asset metadata (only non-stale coarsened `0.1°` lat/lon + month are ever read when `includeCoarseLocation == true`).
    ///   crop: Subject `CGImage` crop to downscale and strip.
    ///   offlinePrediction: Offline BioCLIP/Vision verdict supplying Top-5 candidate context.
    ///   provider: Selected opt-in online provider (`.visionLLM` or `.plantNet`).
    ///   apiKey: User-supplied BYO API key; if blank, falls back to `SpeciesAPIKeyStore` in macOS Keychain.
    ///   includeCoarseLocation: If `true` and asset has a non-stale GPS fix, includes coarsened `0.1°` (~10 km) lat/lon + month.
    ///
    /// Returns:
    ///   Verified `SpeciesPrediction` with `isOnlineVerified = true`.
    ///
    /// Throws:
    ///   `SpeciesIDError.missingAPIKey`, `SpeciesIDError.networkFailure`, or `SpeciesIDError.invalidOnlineResponse`.
    public func verifyOnline(
        asset: PhotoAsset,
        crop: CGImage,
        offlinePrediction: SpeciesPrediction,
        provider: OnlineVerifierKind,
        apiKey: String,
        includeCoarseLocation: Bool
    ) async throws -> SpeciesPrediction {
        let resolvedKey = try resolveAPIKey(explicitKey: apiKey, provider: provider)
        let strippedPayload = try PrivacyPreservingCropEncoder.encodeStrippedJPEG(from: crop)

        let coarseLocation: CoarseLocationContext?
        if includeCoarseLocation,
           !asset.metadata.hasLikelyStaleGPSFix,
           let lat = asset.metadata.latitude,
           let lon = asset.metadata.longitude {
            coarseLocation = CoarseLocationContext(latitude: lat, longitude: lon, captureDate: asset.metadata.captureDate)
        } else {
            coarseLocation = nil
        }

        let cacheKey = makeCacheKey(
            provider: provider,
            sha256Hash: strippedPayload.sha256Hash,
            coarseLocation: coarseLocation
        )
        if let cached = loadCachedPrediction(forKey: cacheKey) {
            if cached.subjectBoundingBox == nil,
               cached.primary.isWildlife,
               let box = offlinePrediction.subjectBoundingBox {
                return SpeciesPrediction(
                    primary: cached.primary,
                    alternatives: cached.alternatives,
                    hasOverconfidenceWarning: cached.hasOverconfidenceWarning,
                    isOutOfRangeOrCaptiveWarning: cached.isOutOfRangeOrCaptiveWarning,
                    diagnosticNote: cached.diagnosticNote,
                    isOnlineVerified: cached.isOnlineVerified,
                    subjectBoundingBox: box
                )
            }
            return cached
        }

        let verified: SpeciesPrediction
        switch provider {
        case .visionLLM:
            verified = try await verifyWithVisionLLM(
                payload: strippedPayload,
                offlinePrediction: offlinePrediction,
                coarseLocation: coarseLocation,
                apiKey: resolvedKey
            )
        case .plantNet:
            verified = try await verifyWithPlantNet(
                payload: strippedPayload,
                offlinePrediction: offlinePrediction,
                apiKey: resolvedKey
            )
        }

        storeCachedPrediction(verified, forKey: cacheKey)
        return verified
    }

    /// Clears both in-memory and on-disk SHA-256 verification caches.
    public func clearCache() {
        memoryCache.removeAll()
        if let cacheDir = cacheDirectoryURL {
            try? FileManager.default.removeItem(at: cacheDir)
        }
    }

    /// Evicts only the in-memory verification cache under memory pressure while retaining on-disk SHA-256 entries.
    public func evictMemoryCache() {
        memoryCache.removeAll()
    }

    // MARK: - Vision-LLM (OpenAI-Compatible & Google Gemini REST)

    private func verifyWithVisionLLM(
        payload: StrippedCropPayload,
        offlinePrediction: SpeciesPrediction,
        coarseLocation: CoarseLocationContext?,
        apiKey: String
    ) async throws -> SpeciesPrediction {
        let top5 = ([offlinePrediction.primary] + offlinePrediction.alternatives).prefix(5)
        let candidateLines = top5.enumerated().map { idx, cand -> String in
            let obsSuffix = cand.localObservationCount.map { ", localObs=\($0)" } ?? ""
            return "\(idx + 1). \(cand.commonName) (\(cand.scientificName)) [rank=\(cand.rank.rawValue), group=\(cand.taxonomicGroup), offlineConf=\(String(format: "%.2f", cand.confidence))\(obsSuffix)]"
        }.joined(separator: "\n")

        let geoLine = coarseLocation.map { "Coarse region/season: \($0.promptDescription)." }
            ?? "Location omitted by user privacy setting."

        let prompt = """
        You are an expert wildlife and botanical taxonomist verifying an offline BioCLIP 2.5 identification from a single cropped photograph.
        Top offline candidates:
        \(candidateLines)
        \(geoLine)

        Examine diagnostic field marks carefully (plumage/pelage patterns, bill/beak shape, leaf venation, petal symmetry, morphology).
        If field marks are insufficient for species-level certainty, roll back to genus or family rather than guessing.
        Respond with ONLY a valid JSON object matching this exact schema:
        {
          "commonName": "string",
          "scientificName": "string",
          "taxonomicGroup": "Birds|Mammals|Insects|Reptiles|Amphibians|Fish|Plants|Fungi|Other",
          "rank": "species|genus|family|order|class|kingdom",
          "confidence": 0.0,
          "diagnosticNote": "Concise 1-2 sentence explanation of observed diagnostic field marks.",
          "isOutOfRangeOrCaptiveWarning": false,
          "alternatives": [
            {
              "commonName": "string",
              "scientificName": "string",
              "taxonomicGroup": "string",
              "rank": "species|genus|family|order|class|kingdom",
              "confidence": 0.0
            }
          ]
        }
        """

        let base64JPEG = payload.jpegData.base64EncodedString()
        let rawJSONText: String

        if apiKey.hasPrefix("AIza") {
            rawJSONText = try await callGeminiREST(prompt: prompt, base64JPEG: base64JPEG, apiKey: apiKey)
        } else {
            rawJSONText = try await callOpenAICompatibleREST(prompt: prompt, base64JPEG: base64JPEG, apiKey: apiKey)
        }

        return try parseVisionLLMJSON(rawJSONText, fallback: offlinePrediction)
    }

    private func callOpenAICompatibleREST(
        prompt: String,
        base64JPEG: String,
        apiKey: String
    ) async throws -> String {
        try SpeciesNetworkSecurity.validateHTTPSURL(llmConfig.openAICompatibleEndpoint)

        var request = URLRequest(url: llmConfig.openAICompatibleEndpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 45
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")

        let body: [String: Any] = [
            "model": llmConfig.openAIModel,
            "temperature": 0.1,
            "response_format": ["type": "json_object"],
            "messages": [
                [
                    "role": "user",
                    "content": [
                        ["type": "text", "text": prompt],
                        [
                            "type": "image_url",
                            "image_url": [
                                "url": "data:image/jpeg;base64,\(base64JPEG)",
                                "detail": "high"
                            ]
                        ]
                    ]
                ]
            ]
        ]

        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await performRequest(request, providerName: "Vision-LLM", apiKey: apiKey)
        try validateHTTPResponse(response, data: data, providerName: "Vision-LLM", apiKey: apiKey)

        struct OpenAIResponse: Decodable {
            struct Choice: Decodable {
                struct Message: Decodable {
                    let content: String?
                }
                let message: Message
            }
            let choices: [Choice]
        }

        let decoded = try JSONDecoder().decode(OpenAIResponse.self, from: data)
        guard let content = decoded.choices.first?.message.content, !content.isEmpty else {
            throw SpeciesIDError.invalidOnlineResponse("OpenAI-compatible response contained empty message content.")
        }
        return content
    }

    private func callGeminiREST(
        prompt: String,
        base64JPEG: String,
        apiKey: String
    ) async throws -> String {
        let model = try Self.validateGeminiModelName(llmConfig.geminiModel)
        guard let url = URL(
            string: "https://generativelanguage.googleapis.com/v1beta/models/\(model):generateContent"
        ) else {
            throw SpeciesIDError.networkFailure("Invalid Gemini endpoint URL for model '\(model)'.")
        }
        try SpeciesNetworkSecurity.validateHTTPSURL(url)

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 45
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")

        let body: [String: Any] = [
            "contents": [
                [
                    "parts": [
                        ["text": prompt],
                        [
                            "inline_data": [
                                "mime_type": "image/jpeg",
                                "data": base64JPEG
                            ]
                        ]
                    ]
                ]
            ],
            "generationConfig": [
                "temperature": 0.1,
                "responseMimeType": "application/json"
            ]
        ]

        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await performRequest(request, providerName: "Gemini Vision-LLM", apiKey: apiKey)
        try validateHTTPResponse(response, data: data, providerName: "Gemini Vision-LLM", apiKey: apiKey)

        struct GeminiResponse: Decodable {
            struct Candidate: Decodable {
                struct Content: Decodable {
                    struct Part: Decodable {
                        let text: String?
                    }
                    let parts: [Part]
                }
                let content: Content
            }
            let candidates: [Candidate]
        }

        let decoded = try JSONDecoder().decode(GeminiResponse.self, from: data)
        guard let text = decoded.candidates.first?.content.parts.compactMap(\.text).joined(),
              !text.isEmpty else {
            throw SpeciesIDError.invalidOnlineResponse("Gemini response did not contain JSON text.")
        }
        return text
    }

    private func parseVisionLLMJSON(
        _ rawText: String,
        fallback: SpeciesPrediction
    ) throws -> SpeciesPrediction {
        let cleaned = Self.stripCodeFences(from: rawText)
        guard let jsonData = cleaned.data(using: .utf8) else {
            throw SpeciesIDError.invalidOnlineResponse("Could not UTF-8 decode Vision-LLM JSON response.")
        }

        struct AltDTO: Decodable {
            let commonName: String
            let scientificName: String
            let taxonomicGroup: String?
            let rank: String?
            let confidence: Double?
        }

        struct VerdictDTO: Decodable {
            let commonName: String
            let scientificName: String
            let taxonomicGroup: String?
            let rank: String?
            let confidence: Double?
            let diagnosticNote: String?
            let isOutOfRangeOrCaptiveWarning: Bool?
            let alternatives: [AltDTO]?
        }

        let verdict: VerdictDTO
        do {
            verdict = try JSONDecoder().decode(VerdictDTO.self, from: jsonData)
        } catch {
            throw SpeciesIDError.invalidOnlineResponse("Failed to parse Vision-LLM JSON verdict: \(error.localizedDescription)")
        }

        let commonName = verdict.commonName.trimmingCharacters(in: .whitespacesAndNewlines)
        let scientificName = verdict.scientificName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !commonName.isEmpty, !scientificName.isEmpty else {
            throw SpeciesIDError.invalidOnlineResponse("Vision-LLM returned an empty species commonName or scientificName.")
        }

        let primaryRank = TaxonomicRank(rawValue: (verdict.rank ?? "species").lowercased()) ?? .species
        let primaryConfidence = Self.clampedConfidence(verdict.confidence, fallback: fallback.primary.confidence)
        let primaryGroup = verdict.taxonomicGroup?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ?? fallback.primary.taxonomicGroup
        let matchedLocalObs = Self.matchingLocalObservationCount(forScientificName: scientificName, in: fallback)

        let primary = SpeciesCandidate(
            commonName: commonName,
            scientificName: scientificName,
            taxonomicGroup: primaryGroup,
            rank: primaryRank,
            confidence: primaryConfidence,
            localObservationCount: matchedLocalObs
        )

        let alternatives = (verdict.alternatives ?? []).compactMap { alt -> SpeciesCandidate? in
            let altCommon = alt.commonName.trimmingCharacters(in: .whitespacesAndNewlines)
            let altSci = alt.scientificName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !altCommon.isEmpty, !altSci.isEmpty else { return nil }
            return SpeciesCandidate(
                commonName: altCommon,
                scientificName: altSci,
                taxonomicGroup: alt.taxonomicGroup?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? primaryGroup,
                rank: TaxonomicRank(rawValue: (alt.rank ?? "species").lowercased()) ?? .species,
                confidence: Self.clampedConfidence(alt.confidence, fallback: 0.0),
                localObservationCount: Self.matchingLocalObservationCount(forScientificName: altSci, in: fallback)
            )
        }.prefix(3)

        return SpeciesPrediction(
            primary: primary,
            alternatives: Array(alternatives),
            hasOverconfidenceWarning: false,
            isOutOfRangeOrCaptiveWarning: verdict.isOutOfRangeOrCaptiveWarning ?? fallback.isOutOfRangeOrCaptiveWarning,
            diagnosticNote: verdict.diagnosticNote ?? "Verified online via candidate-grounded Vision-LLM.",
            isOnlineVerified: true,
            subjectBoundingBox: primary.isWildlife ? fallback.subjectBoundingBox : nil
        )
    }

    // MARK: - Pl@ntNet v2 REST API

    private func verifyWithPlantNet(
        payload: StrippedCropPayload,
        offlinePrediction: SpeciesPrediction,
        apiKey: String
    ) async throws -> SpeciesPrediction {
        var components = URLComponents(string: "https://my-api.plantnet.org/v2/identify/all")
        components?.queryItems = [
            URLQueryItem(name: "api-key", value: apiKey),
            URLQueryItem(name: "include-related-images", value: "false"),
            URLQueryItem(name: "no-reject", value: "false"),
            URLQueryItem(name: "lang", value: "en")
        ]
        guard let url = components?.url else {
            throw SpeciesIDError.networkFailure("Could not construct Pl@ntNet v2 URL.")
        }
        try SpeciesNetworkSecurity.validateHTTPSURL(url)

        let boundary = "KestrelPlantNet-\(UUID().uuidString)"
        var body = Data()
        func append(_ string: String) {
            if let d = string.data(using: .utf8) { body.append(d) }
        }

        append("--\(boundary)\r\n")
        append("Content-Disposition: form-data; name=\"organs\"\r\n\r\n")
        append("auto\r\n")

        append("--\(boundary)\r\n")
        append("Content-Disposition: form-data; name=\"images\"; filename=\"crop.jpg\"\r\n")
        append("Content-Type: image/jpeg\r\n\r\n")
        body.append(payload.jpegData)
        append("\r\n--\(boundary)--\r\n")

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 45
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body

        let (data, response) = try await performRequest(request, providerName: "Pl@ntNet v2", apiKey: apiKey)
        try validateHTTPResponse(response, data: data, providerName: "Pl@ntNet v2", apiKey: apiKey)

        struct PlantNetResponse: Decodable {
            struct TaxonRef: Decodable {
                let scientificNameWithoutAuthor: String?
            }
            struct SpeciesInfo: Decodable {
                let scientificNameWithoutAuthor: String
                let commonNames: [String]?
                let genus: TaxonRef?
                let family: TaxonRef?
            }
            struct MatchResult: Decodable {
                let score: Double
                let species: SpeciesInfo
            }
            let results: [MatchResult]
            let bestMatch: String?
        }

        let decoded: PlantNetResponse
        do {
            decoded = try JSONDecoder().decode(PlantNetResponse.self, from: data)
        } catch {
            throw SpeciesIDError.invalidOnlineResponse("Failed to decode Pl@ntNet v2 JSON: \(error.localizedDescription)")
        }

        guard let top = decoded.results.first else {
            throw SpeciesIDError.invalidOnlineResponse("Pl@ntNet v2 returned no plant matches.")
        }

        let topSci = top.species.scientificNameWithoutAuthor.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !topSci.isEmpty else {
            throw SpeciesIDError.invalidOnlineResponse("Pl@ntNet v2 returned an empty scientific name.")
        }
        let topScore = Self.clampedConfidence(top.score, fallback: 0.0)
        let topCommon = top.species.commonNames?.first?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? topSci
        let primary: SpeciesCandidate
        let note: String

        if topScore >= SpeciesFusionClassifier.rollUpConfidenceThreshold {
            primary = SpeciesCandidate(
                commonName: topCommon,
                scientificName: topSci,
                taxonomicGroup: "Plants",
                rank: .species,
                confidence: topScore,
                localObservationCount: Self.matchingLocalObservationCount(forScientificName: topSci, in: offlinePrediction)
            )
            note = String(format: "Verified flora via Pl@ntNet v2 (score %.0f%%).", topScore * 100.0)
        } else if let genus = top.species.genus?.scientificNameWithoutAuthor?.trimmingCharacters(in: .whitespacesAndNewlines), !genus.isEmpty {
            let genusScore = decoded.results
                .filter { $0.species.genus?.scientificNameWithoutAuthor == genus }
                .reduce(0.0) { $0 + Self.clampedConfidence($1.score, fallback: 0.0) }
            primary = SpeciesCandidate(
                commonName: "\(genus) (Genus)",
                scientificName: genus,
                taxonomicGroup: "Plants",
                rank: .genus,
                confidence: Self.clampedConfidence(max(topScore, genusScore), fallback: topScore),
                localObservationCount: nil
            )
            note = String(format: "Pl@ntNet v2 top species (%@) scored %.0f%% (<70%%); rolled back to genus %@.", topSci, topScore * 100.0, genus)
        } else {
            primary = SpeciesCandidate(
                commonName: topCommon,
                scientificName: topSci,
                taxonomicGroup: "Plants",
                rank: .species,
                confidence: topScore,
                localObservationCount: Self.matchingLocalObservationCount(forScientificName: topSci, in: offlinePrediction)
            )
            note = String(format: "Pl@ntNet v2 best match scored %.0f%%.", topScore * 100.0)
        }

        let alternatives = decoded.results.dropFirst().prefix(3).compactMap { match -> SpeciesCandidate? in
            let altSci = match.species.scientificNameWithoutAuthor.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !altSci.isEmpty else { return nil }
            let altCommon = match.species.commonNames?.first?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? altSci
            return SpeciesCandidate(
                commonName: altCommon,
                scientificName: altSci,
                taxonomicGroup: "Plants",
                rank: .species,
                confidence: Self.clampedConfidence(match.score, fallback: 0.0),
                localObservationCount: Self.matchingLocalObservationCount(forScientificName: altSci, in: offlinePrediction)
            )
        }

        return SpeciesPrediction(
            primary: primary,
            alternatives: alternatives,
            hasOverconfidenceWarning: false,
            isOutOfRangeOrCaptiveWarning: false,
            diagnosticNote: note,
            isOnlineVerified: true,
            subjectBoundingBox: primary.isWildlife ? offlinePrediction.subjectBoundingBox : nil
        )
    }

    // MARK: - Helpers & Cache

    private func resolveAPIKey(explicitKey: String, provider: OnlineVerifierKind) throws -> String {
        let trimmed = explicitKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed
        }
        do {
            if let stored = try keyStore.readAPIKey(for: provider),
               !stored.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return stored.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        } catch {
            Self.logger.error(
                "Keychain lookup failed for \(provider.rawValue, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
            throw error
        }
        throw SpeciesIDError.missingAPIKey(provider: provider.rawValue)
    }

    private func performRequest(
        _ request: URLRequest,
        providerName: String,
        apiKey: String
    ) async throws -> (Data, URLResponse) {
        do {
            return try await transport(request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let speciesError as SpeciesIDError {
            switch speciesError {
            case .networkFailure(let reason):
                let scrubbed = Self.scrubSecrets(reason, apiKey: apiKey)
                Self.logger.error("\(providerName, privacy: .public) request failed: \(scrubbed, privacy: .public)")
                throw SpeciesIDError.networkFailure(scrubbed)
            default:
                throw speciesError
            }
        } catch let urlError as URLError {
            let scrubbedDesc = Self.scrubSecrets(urlError.localizedDescription, apiKey: apiKey)
            let scrubbedFailingURL = urlError.failingURL.map { Self.scrubSecrets($0.absoluteString, apiKey: apiKey) }
            let detail = scrubbedFailingURL.map { "\(scrubbedDesc) (\($0))" } ?? scrubbedDesc
            Self.logger.error("\(providerName, privacy: .public) URLError (\(urlError.code.rawValue)): \(detail, privacy: .public)")
            throw SpeciesIDError.networkFailure("\(providerName) request failed: \(scrubbedDesc)")
        } catch {
            let scrubbed = Self.scrubSecrets(error.localizedDescription, apiKey: apiKey)
            Self.logger.error("\(providerName, privacy: .public) transport error: \(scrubbed, privacy: .public)")
            throw SpeciesIDError.networkFailure("\(providerName) request failed: \(scrubbed)")
        }
    }

    private func validateHTTPResponse(
        _ response: URLResponse,
        data: Data,
        providerName: String,
        apiKey: String
    ) throws {
        guard let http = response as? HTTPURLResponse else { return }
        guard (200...299).contains(http.statusCode) else {
            switch http.statusCode {
            case 401:
                throw SpeciesIDError.networkFailure(
                    "\(providerName) rejected the API key (HTTP 401 Unauthorized). Check your key in Settings → Wildlife ID & Privacy."
                )
            case 403:
                throw SpeciesIDError.networkFailure(
                    "\(providerName) denied access (HTTP 403 Forbidden). Verify your API key permissions or account quota."
                )
            case 429:
                throw SpeciesIDError.networkFailure(
                    "\(providerName) rate limit exceeded (HTTP 429 Too Many Requests). Please wait a moment and try again."
                )
            default:
                let rawSnippet = String(data: data.prefix(300), encoding: .utf8) ?? ""
                let scrubbedSnippet = Self.scrubSecrets(rawSnippet, apiKey: apiKey)
                throw SpeciesIDError.networkFailure("\(providerName) returned HTTP \(http.statusCode): \(scrubbedSnippet)")
            }
        }
    }

    private static func validateGeminiModelName(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed != ".",
              trimmed != "..",
              !trimmed.contains(".."),
              trimmed.range(of: "^[A-Za-z0-9._-]+$", options: .regularExpression) != nil else {
            throw SpeciesIDError.networkFailure("Invalid Gemini model identifier '\(raw)'.")
        }
        return trimmed
    }

    private static func clampedConfidence(_ value: Double?, fallback: Double = 0.0) -> Double {
        let raw = value ?? fallback
        guard raw.isFinite else {
            return fallback.isFinite ? max(0.0, min(1.0, fallback)) : 0.0
        }
        return max(0.0, min(1.0, raw))
    }

    private static func matchingLocalObservationCount(
        forScientificName scientificName: String,
        in fallback: SpeciesPrediction
    ) -> Int? {
        if TaxonNameNormalizer.areEquivalent(scientificName, fallback.primary.scientificName) {
            return fallback.primary.localObservationCount
        }
        for alt in fallback.alternatives {
            if TaxonNameNormalizer.areEquivalent(scientificName, alt.scientificName) {
                return alt.localObservationCount
            }
        }
        return nil
    }

    private static func scrubSecrets(_ text: String, apiKey: String) -> String {
        var result = text
        // Scrub Pl@ntNet query-string api-key=... parameters regardless of key formatting.
        result = result.replacingOccurrences(
            of: #"(?i)(api-key=)[^&\s"'<>)]+"#,
            with: "$1REDACTED",
            options: .regularExpression
        )
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedKey.isEmpty {
            result = result.replacingOccurrences(of: trimmedKey, with: "REDACTED")
            if let encoded = trimmedKey.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
               encoded != trimmedKey {
                result = result.replacingOccurrences(of: encoded, with: "REDACTED")
            }
        }
        return result
    }

    private func makeCacheKey(
        provider: OnlineVerifierKind,
        sha256Hash: String,
        coarseLocation: CoarseLocationContext?
    ) -> String {
        let geoKey = coarseLocation?.cacheKeyFragment ?? "nogeo"
        return "\(SpeciesAPIKeyStore.accountName(for: provider))_\(sha256Hash)_\(geoKey)"
    }

    private func loadCachedPrediction(forKey key: String) -> SpeciesPrediction? {
        if let hit = memoryCache[key] {
            return hit
        }
        guard let cacheDir = cacheDirectoryURL else { return nil }
        let fileURL = cacheDir.appendingPathComponent("\(key).json")
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode(SpeciesPrediction.self, from: data) else {
            return nil
        }
        memoryCache[key] = decoded
        return decoded
    }

    private func storeCachedPrediction(_ prediction: SpeciesPrediction, forKey key: String) {
        memoryCache[key] = prediction
        guard let cacheDir = cacheDirectoryURL else { return }
        do {
            try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
            let fileURL = cacheDir.appendingPathComponent("\(key).json")
            let data = try JSONEncoder().encode(prediction)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            // Disk cache failures are non-fatal; in-memory cache still holds the verified result.
        }
    }

    private static func stripCodeFences(from text: String) -> String {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("```") {
            if let firstNewline = trimmed.firstIndex(of: "\n") {
                trimmed = String(trimmed[trimmed.index(after: firstNewline)...])
            }
            if trimmed.hasSuffix("```") {
                trimmed = String(trimmed.dropLast(3))
            }
            trimmed = trimmed.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return trimmed
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
