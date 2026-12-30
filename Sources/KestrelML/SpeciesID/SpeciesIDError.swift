import Foundation

/// Structured errors emitted by Kestrel's Phase 4 offline and opt-in online species identification pipeline.
public enum SpeciesIDError: Error, LocalizedError, Sendable, Equatable {
    /// One or more required 4-part BioCLIP Core ML model files (`part0..part3`) are missing.
    case missingModelPart(partIndex: Int, expectedPath: String)
    /// Failed to compile or load a Core ML model part.
    case modelLoadFailed(partIndex: Int, reason: String)
    /// Failed to preprocess a `CGImage` into a 224x224 normalized RGB tensor.
    case imagePreprocessingFailed(String)
    /// Core ML produced an unexpected tensor shape, dtype, or non-finite embedding.
    case invalidEmbeddingOutput(String)
    /// Local or remote model pack directory/manifest is incomplete or malformed.
    case invalidModelPack(String)
    /// Downloaded model pack artifact failed SHA-256 integrity verification.
    case checksumMismatch(filename: String, expected: String, actual: String)
    /// Network or HTTP failure while downloading a model pack or querying an online verifier.
    case networkFailure(String)
    /// Required BYO API key was not supplied or not found in macOS Keychain.
    case missingAPIKey(provider: String)
    /// macOS Keychain operation failed with an `OSStatus` code.
    case keychainError(status: Int32, operation: String)
    /// Online verification provider returned an invalid or unparseable response.
    case invalidOnlineResponse(String)
    /// Taxonomy embedding bank is missing or corrupted.
    case invalidTaxonomyBank(String)

    public var errorDescription: String? {
        switch self {
        case let .missingModelPart(partIndex, expectedPath):
            return "BioCLIP model part \(partIndex) is missing at \(expectedPath)."
        case let .modelLoadFailed(partIndex, reason):
            return "Failed to load BioCLIP model part \(partIndex): \(reason)"
        case let .imagePreprocessingFailed(reason):
            return "Failed to preprocess crop for BioCLIP encoder: \(reason)"
        case let .invalidEmbeddingOutput(reason):
            return "BioCLIP encoder produced an invalid embedding: \(reason)"
        case let .invalidModelPack(reason):
            return "Invalid species model pack: \(reason)"
        case let .checksumMismatch(filename, expected, actual):
            return "SHA-256 checksum mismatch for \(filename): expected \(expected), got \(actual)."
        case let .networkFailure(reason):
            return "Species ID network request failed: \(reason)"
        case let .missingAPIKey(provider):
            return "No API key configured for \(provider). Add your key in Settings → Wildlife ID & Privacy."
        case let .keychainError(status, operation):
            return "Keychain \(operation) failed with OSStatus \(status)."
        case let .invalidOnlineResponse(reason):
            return "Online species verifier returned an unreadable response: \(reason)"
        case let .invalidTaxonomyBank(reason):
            return "Species taxonomy bank error: \(reason)"
        }
    }
}
