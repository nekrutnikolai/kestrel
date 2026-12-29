import Foundation
import Metal

/// Thread-safe box for immutable GPU `MTLTexture` handles passed across Swift 6 concurrency domains.
///
/// Metal textures are safe for concurrent read access once their GPU render pass completes.
public struct SendableTexture: @unchecked Sendable {
    public let texture: MTLTexture

    public init(_ texture: MTLTexture) {
        self.texture = texture
    }
}

/// Bounded LRU cache for GPU `MTLTexture`s over Apple Silicon Unified Memory (ADR-003).
///
/// Tracks exact GPU byte usage and evicts least-recently-used textures to stay within
/// the configured working-set budget on 16 GB+ Apple Silicon Macs.
public final class TextureCache: @unchecked Sendable {
    private struct Entry {
        let texture: SendableTexture
        let byteSize: Int
        var lastAccess: UInt64
    }

    public let maxBytes: Int
    private let lock = NSLock()
    private var currentBytes: Int = 0
    private var clock: UInt64 = 0
    private var entries: [String: Entry] = [:]

    /// Creates a bounded GPU texture cache.
    ///
    /// Args:
    ///   maxBytes: Maximum total GPU texture memory budget in bytes (default 768 MB).
    public init(maxBytes: Int = 768 * 1024 * 1024) {
        self.maxBytes = maxBytes
    }

    public var usedBytes: Int {
        lock.withLock { currentBytes }
    }

    public var count: Int {
        lock.withLock { entries.count }
    }

    /// Returns a cached texture and refreshes its LRU recency timestamp.
    ///
    /// Args:
    ///   key: Unique asset identifier.
    ///
    /// Returns:
    ///   The cached `SendableTexture`, or `nil` on cache miss.
    public func texture(for key: String) -> SendableTexture? {
        lock.withLock {
            guard var entry = entries[key] else { return nil }
            clock &+= 1
            entry.lastAccess = clock
            entries[key] = entry
            return entry.texture
        }
    }

    /// Inserts or replaces a texture in the cache, evicting oldest entries above `maxBytes`.
    ///
    /// Args:
    ///   texture: GPU texture to retain in Unified Memory.
    ///   key: Unique asset identifier.
    public func insert(_ texture: SendableTexture, for key: String) {
        lock.withLock {
            let bytes = Self.estimatedByteSize(for: texture.texture)
            if let existing = entries.removeValue(forKey: key) {
                currentBytes -= existing.byteSize
            }

            clock &+= 1
            entries[key] = Entry(texture: texture, byteSize: bytes, lastAccess: clock)
            currentBytes += bytes
            evictIfNeededLocked(keeping: key)
        }
    }

    /// Removes a specific cached texture by key.
    ///
    /// Args:
    ///   key: Unique asset identifier to evict.
    public func remove(for key: String) {
        lock.withLock {
            if let existing = entries.removeValue(forKey: key) {
                currentBytes -= existing.byteSize
            }
        }
    }

    /// Clears all cached textures and releases their GPU memory.
    public func removeAll() {
        lock.withLock {
            entries.removeAll()
            currentBytes = 0
        }
    }

    private func evictIfNeededLocked(keeping protectedKey: String) {
        while currentBytes > maxBytes && entries.count > 1 {
            guard let oldest = entries
                .filter({ $0.key != protectedKey })
                .min(by: { $0.value.lastAccess < $1.value.lastAccess }) else {
                break
            }
            entries.removeValue(forKey: oldest.key)
            currentBytes -= oldest.value.byteSize
        }
    }

    /// Estimates uncompressed GPU memory footprint for a 2D `MTLTexture`.
    ///
    /// Args:
    ///   texture: Metal texture to measure.
    ///
    /// Returns:
    ///   Estimated byte size based on dimensions and pixel format.
    public static func estimatedByteSize(for texture: MTLTexture) -> Int {
        let bpp: Int
        switch texture.pixelFormat {
        case .rgba16Float, .rgba16Unorm: bpp = 8
        case .rgba32Float: bpp = 16
        case .bgra8Unorm, .bgra8Unorm_srgb, .rgba8Unorm, .rgba8Unorm_srgb: bpp = 4
        default: bpp = 8
        }
        return texture.width * texture.height * bpp
    }
}
