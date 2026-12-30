import Foundation
import KestrelCore

/// Errors thrown during non-destructive disk export, master encoding, or Apple Photos write-back.
public enum LibraryExportError: Error, LocalizedError, Sendable {
    /// Apple Photos `.readWrite` authorization is not `.authorized`.
    case unauthorized(currentStatusDescription: String)
    /// The target local export directory could not be created or accessed.
    case destinationCreationFailed(URL, underlying: String)
    /// A source local file or PhotoKit asset could not be located.
    case assetNotFound(String)
    /// A local source file could not be copied to the export destination.
    case fileCopyFailed(source: URL, destination: URL, underlying: String)
    /// Master image encoding failed across primary and fallback encoders.
    case encodingFailed(title: String, format: ExportMasterFormat, reason: String)
    /// PhotoKit failed while creating an album, importing an asset, or updating Favorites.
    case photoKitOperationFailed(String)

    public var errorDescription: String? {
        switch self {
        case let .unauthorized(status):
            return "Apple Photos read/write access is required to export or update Favorites (current status: \(status)). Grant Full Access in System Settings → Privacy & Security → Photos."
        case let .destinationCreationFailed(url, underlying):
            return "Could not prepare export directory '\(url.path)': \(underlying)"
        case let .assetNotFound(identifier):
            return "The photo asset '\(identifier)' could not be found."
        case let .fileCopyFailed(source, destination, underlying):
            return "Failed to copy '\(source.lastPathComponent)' to '\(destination.path)': \(underlying)"
        case let .encodingFailed(title, format, reason):
            return "Failed to encode merged master '\(title)' as \(format.rawValue): \(reason)"
        case let .photoKitOperationFailed(reason):
            return "Apple Photos operation failed: \(reason)"
        }
    }
}
