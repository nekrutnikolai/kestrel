import Dispatch
import Foundation
import Metal

/// Thread-safe box for immutable GPU `MTLTexture` handles passed across Swift 6 concurrency domains.
///
/// Metal textures are safe for concurrent read access once their GPU render and mipmap passes complete.
public struct SendableTexture: @unchecked Sendable {
    public let texture: MTLTexture

    /// Wraps a completed GPU `MTLTexture` for cross-actor transport.
    ///
    /// Args:
    ///   texture: Immutable `MTLTexture` ready for shader sampling.
    public init(_ texture: MTLTexture) {
        self.texture = texture
    }

    /// Width of the underlying texture in pixels.
    public var width: Int { texture.width }

    /// Height of the underlying texture in pixels.
    public var height: Int { texture.height }
}

/// Bounded LRU cache for GPU `MTLTexture`s over Apple Silicon Unified Memory (ADR-003).
///
/// Sizes dynamically against `MTLDevice.recommendedMaxWorkingSetSize`, accounts for mipmap
/// memory overhead, and automatically evicts cached textures under macOS memory-pressure warnings.
public final class TextureCache: @unchecked Sendable {
    private struct Entry {
        let texture: SendableTexture
        let byteSize: Int
        var lastAccess: UInt64
    }

    /// Default GPU texture cache ceiling (`384 MiB`), retaining two 40 MP 10-bit `#full` textures,
    /// mipmapped `#4k` working textures, and `#scrub` previews while preserving Unified Memory headroom
    /// per Apple's Human Interface Guidelines (`https://developer.apple.com/design/human-interface-guidelines`).
    public static let defaultMaxBytes: Int = 384 * 1024 * 1024

    public let maxBytes: Int
    private let lock = NSLock()
    private var residentBytes: Int = 0
    private var clock: UInt64 = 0
    private var entries: [String: Entry] = [:]
    private var pressureSource: DispatchSourceMemoryPressure?

    /// Creates a bounded GPU texture cache with an explicit byte budget.
    ///
    /// Args:
    ///   maxBytes: Maximum total GPU texture memory budget in bytes (default `384 MiB`).
    ///   observeMemoryPressure: If `true`, listens to macOS system memory-pressure events to purge textures.
    public init(maxBytes: Int = TextureCache.defaultMaxBytes, observeMemoryPressure: Bool = true) {
        self.maxBytes = max(65_536, maxBytes)
        if observeMemoryPressure {
            installMemoryPressureHandler()
        }
    }

    /// Creates a bounded GPU texture cache sized to 12.5% of the Metal device's recommended working set
    /// (capped at `384 MiB`).
    ///
    /// Keeps Unified Memory headroom responsive per Apple Human Interface Guidelines
    /// (`https://developer.apple.com/design/human-interface-guidelines`).
    ///
    /// Args:
    ///   device: Active Apple Silicon `MTLDevice`.
    public convenience init(device: MTLDevice) {
        let recommendedEighth = Int(device.recommendedMaxWorkingSetSize / 8)
        let clamped = min(Self.defaultMaxBytes, max(192 * 1024 * 1024, recommendedEighth))
        self.init(maxBytes: clamped, observeMemoryPressure: true)
    }

    deinit {
        pressureSource?.cancel()
    }

    /// Thread-safe snapshot of the current resident GPU texture footprint in bytes.
    ///
    /// Tracks Unified Memory texture residency under the internal lock for live diagnostics
    /// per Apple's Human Interface Guidelines (`https://developer.apple.com/design/human-interface-guidelines`).
    ///
    /// Returns:
    ///   Estimated resident GPU texture bytes currently retained in the cache.
    public var currentBytes: Int {
        lock.withLock { residentBytes }
    }

    /// Configured GPU texture memory ceiling in bytes (for example, `384 MiB`).
    ///
    /// Surfaces the active Unified Memory budget alongside `currentBytes` and `count`
    /// per Apple's Human Interface Guidelines (`https://developer.apple.com/design/human-interface-guidelines`).
    ///
    /// Returns:
    ///   Maximum configured GPU texture cache byte limit.
    public var maxByteLimit: Int {
        maxBytes
    }

    /// Total estimated bytes currently retained in the cache (alias of `currentBytes`).
    ///
    /// Returns:
    ///   Estimated resident GPU texture bytes currently retained in the cache.
    public var usedBytes: Int {
        currentBytes
    }

    /// Number of textures currently retained in the cache.
    ///
    /// Returns:
    ///   Thread-safe count of resident cached texture entries.
    public var count: Int {
        lock.withLock { entries.count }
    }

    /// Returns a cached texture and refreshes its LRU recency timestamp.
    ///
    /// Args:
    ///   key: Unique asset cache key.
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
    ///   key: Unique asset cache key.
    public func insert(_ texture: SendableTexture, for key: String) {
        lock.withLock {
            let bytes = Self.estimatedByteSize(for: texture.texture)
            if let existing = entries.removeValue(forKey: key) {
                residentBytes -= existing.byteSize
            }

            clock &+= 1
            entries[key] = Entry(texture: texture, byteSize: bytes, lastAccess: clock)
            residentBytes += bytes
            evictIfNeededLocked(targetBytes: maxBytes, keeping: key)
        }
    }

    /// Removes a specific cached texture by key.
    ///
    /// Args:
    ///   key: Unique asset cache key to evict.
    public func remove(for key: String) {
        lock.withLock {
            if let existing = entries.removeValue(forKey: key) {
                residentBytes -= existing.byteSize
            }
        }
    }

    /// Evicts least-recently-used textures until total retained bytes are at or below `targetBytes`.
    ///
    /// Supports staged Unified Memory pressure trimming so interactive canvas navigation stays responsive
    /// per `https://developer.apple.com/design/human-interface-guidelines`.
    ///
    /// Args:
    ///   targetBytes: Target maximum retained byte budget (`<= 0` purges all cached textures).
    public func trim(toBytes targetBytes: Int) {
        let clampedTarget = max(0, targetBytes)
        if clampedTarget == 0 {
            removeAll()
            return
        }
        lock.withLock {
            evictIfNeededLocked(targetBytes: clampedTarget, keeping: nil)
            if entries.isEmpty {
                residentBytes = 0
            }
        }
    }

    /// Clears all cached textures and releases their GPU memory.
    public func removeAll() {
        lock.withLock {
            entries.removeAll()
            residentBytes = 0
        }
    }

    private func installMemoryPressureHandler() {
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: DispatchQueue.global(qos: .utility)
        )
        source.setEventHandler { [weak self, weak source] in
            guard let self, let source else { return }
            let event = source.data
            if event.contains(.critical) {
                self.removeAll()
            } else {
                self.lock.withLock {
                    self.evictIfNeededLocked(targetBytes: self.maxBytes / 4, keeping: nil)
                }
            }
        }
        source.resume()
        self.pressureSource = source
    }

    private func evictIfNeededLocked(targetBytes: Int, keeping protectedKey: String?) {
        while residentBytes > targetBytes && entries.count > (protectedKey == nil ? 0 : 1) {
            guard let oldest = entries
                .filter({ $0.key != protectedKey })
                .min(by: { $0.value.lastAccess < $1.value.lastAccess }) else {
                break
            }
            entries.removeValue(forKey: oldest.key)
            residentBytes -= oldest.value.byteSize
        }
    }

    /// Estimates uncompressed GPU memory footprint for a 2D `MTLTexture`, honoring Metal's
    /// actual `allocatedSize` when available and including mipmap levels only when
    /// `texture.mipmapLevelCount > 1`.
    ///
    /// Args:
    ///   texture: Metal texture to measure.
    ///
    /// Returns:
    ///   Allocated or estimated byte size based on dimensions, pixel format, and mipmap chain.
    public static func estimatedByteSize(for texture: MTLTexture) -> Int {
        if texture.allocatedSize > 0 {
            return texture.allocatedSize
        }
        let bpp: Int
        switch texture.pixelFormat {
        case .r8Unorm, .r8Snorm, .r8Uint, .r8Sint, .a8Unorm:
            bpp = 1
        case .r16Float, .r16Unorm, .r16Snorm, .r16Uint, .r16Sint,
             .rg8Unorm, .rg8Snorm, .rg8Uint, .rg8Sint:
            bpp = 2
        case .r32Float, .r32Uint, .r32Sint,
             .rg16Float, .rg16Unorm, .rg16Snorm, .rg16Uint, .rg16Sint,
             .bgra8Unorm, .bgra8Unorm_srgb, .rgba8Unorm, .rgba8Unorm_srgb,
             .bgr10a2Unorm, .rgb10a2Unorm, .bgr10_xr, .bgr10_xr_srgb:
            bpp = 4
        case .rgba16Float, .rgba16Unorm, .rgba16Snorm, .rgba16Uint, .rgba16Sint,
             .rg32Float, .rg32Uint, .rg32Sint:
            bpp = 8
        case .rgba32Float, .rgba32Uint, .rgba32Sint:
            bpp = 16
        default:
            bpp = 8
        }
        let base = texture.width * texture.height * bpp
        return texture.mipmapLevelCount > 1 ? (base * 4) / 3 : base
    }
}
