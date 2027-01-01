import CoreGraphics
import CoreImage
import Darwin
import Dispatch
import Foundation
import ImageIO
import KestrelCore
import Metal

/// Errors raised during Tier 1 preview extraction, Tier 1.5 fast Unified Memory upload, or Tier 2 GPU RAW demosaicing.
public enum RAWDecodeError: Error, LocalizedError, Sendable {
    case unreadableSource
    case demosaicFailed
    case textureAllocationFailed
    case gpuRenderFailed(String)

    public var errorDescription: String? {
        switch self {
        case .unreadableSource: return "Unable to read image or RAW file."
        case .demosaicFailed: return "GPU RAW demosaic failed."
        case .textureAllocationFailed: return "Failed to allocate Metal texture."
        case let .gpuRenderFailed(msg): return "Metal GPU render failed: \(msg)"
        }
    }
}

/// Pluggable RAW decoder interface (ADR-002): native `CIRAWFilter` by default,
/// with an extension seam for `LibRaw` if future camera formats require it.
public protocol RAWDecoder: Sendable {
    /// Extracts a fast Tier 1 preview `CGImage` from a file URL.
    ///
    /// Args:
    ///   url: Local file URL of the RAW or standard image.
    ///   maxPixelSize: Maximum longest-edge dimension in pixels.
    ///
    /// Returns:
    ///   Orientation-corrected `CGImage` preview.
    ///
    /// Throws:
    ///   `RAWDecodeError` if decoding fails, or `CancellationError` if cancelled.
    func decodePreview(from url: URL, maxPixelSize: Int) async throws -> CGImage

    /// Extracts a fast Tier 1 preview `CGImage` from in-memory bytes.
    ///
    /// Args:
    ///   data: Encoded RAW or standard image bytes.
    ///   maxPixelSize: Maximum longest-edge dimension in pixels.
    ///
    /// Returns:
    ///   Orientation-corrected `CGImage` preview.
    ///
    /// Throws:
    ///   `RAWDecodeError` if decoding fails, or `CancellationError` if cancelled.
    func decodePreview(from data: Data, maxPixelSize: Int) async throws -> CGImage

    /// Demosaics or decodes a local image URL on GPU into a Display P3 `MTLTexture`.
    ///
    /// Args:
    ///   url: Local file URL of the RAW or standard image.
    ///   maxDimension: Optional longest-edge cap in pixels (`nil` decodes full sensor resolution without mipmaps).
    ///   metalContext: Shared Apple Silicon Metal and Display P3 Core Image context.
    ///
    /// Returns:
    ///   A Display P3 `.bgr10a2Unorm` (with `.rgba16Float` fallback) `SendableTexture`.
    ///
    /// Throws:
    ///   `RAWDecodeError` if demosaicing or GPU rendering fails, or `CancellationError` if cancelled.
    func decodeGPU(from url: URL, maxDimension: Int?, metalContext: MetalContext) async throws -> SendableTexture

    /// Demosaics or decodes a local image URL on GPU with explicit interactive vs. background priority.
    ///
    /// Args:
    ///   url: Local file URL of the RAW or standard image.
    ///   maxDimension: Optional longest-edge cap in pixels (`nil` decodes full sensor resolution without mipmaps).
    ///   metalContext: Shared Apple Silicon Metal and Display P3 Core Image context.
    ///   isInteractive: `true` for interactive Loupe zoom/selection (LIFO preemption), `false` for background prefetches (FIFO).
    ///
    /// Returns:
    ///   A Display P3 `.bgr10a2Unorm` (with `.rgba16Float` fallback) `SendableTexture`.
    ///
    /// Throws:
    ///   `RAWDecodeError` if demosaicing or GPU rendering fails, or `CancellationError` if cancelled.
    func decodeGPU(
        from url: URL,
        maxDimension: Int?,
        metalContext: MetalContext,
        isInteractive: Bool
    ) async throws -> SendableTexture

    /// Demosaics or decodes in-memory image bytes on GPU into a Display P3 `MTLTexture`.
    ///
    /// Args:
    ///   data: Original RAW or standard image bytes.
    ///   isRAW: Whether to invoke `CIRAWFilter`.
    ///   identifierHint: Optional Uniform Type Identifier string aiding RAW container detection.
    ///   orientation: Optional PhotoKit `CGImagePropertyOrientation` override.
    ///   maxDimension: Optional longest-edge cap in pixels (`nil` decodes full sensor resolution without mipmaps).
    ///   metalContext: Shared Apple Silicon Metal and Display P3 Core Image context.
    ///
    /// Returns:
    ///   A Display P3 `.bgr10a2Unorm` (with `.rgba16Float` fallback) `SendableTexture`.
    ///
    /// Throws:
    ///   `RAWDecodeError` if demosaicing or GPU rendering fails, or `CancellationError` if cancelled.
    func decodeGPU(
        from data: Data,
        isRAW: Bool,
        identifierHint: String?,
        orientation: CGImagePropertyOrientation?,
        maxDimension: Int?,
        metalContext: MetalContext
    ) async throws -> SendableTexture

    /// Demosaics or decodes in-memory image bytes on GPU with explicit interactive vs. background priority.
    ///
    /// Args:
    ///   data: Original RAW or standard image bytes.
    ///   isRAW: Whether to invoke `CIRAWFilter`.
    ///   identifierHint: Optional Uniform Type Identifier string aiding RAW container detection.
    ///   orientation: Optional PhotoKit `CGImagePropertyOrientation` override.
    ///   maxDimension: Optional longest-edge cap in pixels (`nil` decodes full sensor resolution without mipmaps).
    ///   metalContext: Shared Apple Silicon Metal and Display P3 Core Image context.
    ///   isInteractive: `true` for interactive Loupe zoom/selection (LIFO preemption), `false` for background prefetches (FIFO).
    ///
    /// Returns:
    ///   A Display P3 `.bgr10a2Unorm` (with `.rgba16Float` fallback) `SendableTexture`.
    ///
    /// Throws:
    ///   `RAWDecodeError` if demosaicing or GPU rendering fails, or `CancellationError` if cancelled.
    func decodeGPU(
        from data: Data,
        isRAW: Bool,
        identifierHint: String?,
        orientation: CGImagePropertyOrientation?,
        maxDimension: Int?,
        metalContext: MetalContext,
        isInteractive: Bool
    ) async throws -> SendableTexture
    /// Demosaics or decodes a local image URL on GPU with explicit interactive priority and mipmap control.
    ///
    /// Args:
    ///   url: Local file URL of the RAW or standard image.
    ///   maxDimension: Optional longest-edge cap in pixels (`nil` decodes full sensor resolution without mipmaps).
    ///   metalContext: Shared Apple Silicon Metal and Display P3 Core Image context.
    ///   isInteractive: `true` for interactive Loupe zoom/selection (LIFO preemption), `false` for background prefetches (FIFO).
    ///   allowMipmaps: When `false`, skips mipmap allocation and blit generation even for working-resolution textures
    ///     (saving ~33% GPU RAM for compute consumers such as focus stacking).
    ///
    /// Returns:
    ///   A Display P3 `.bgr10a2Unorm` (with `.rgba16Float` fallback) `SendableTexture`.
    ///
    /// Throws:
    ///   `RAWDecodeError` if demosaicing or GPU rendering fails, or `CancellationError` if cancelled.
    func decodeGPU(
        from url: URL,
        maxDimension: Int?,
        metalContext: MetalContext,
        isInteractive: Bool,
        allowMipmaps: Bool
    ) async throws -> SendableTexture

    /// Demosaics or decodes in-memory image bytes on GPU with explicit interactive priority and mipmap control.
    ///
    /// Args:
    ///   data: Original RAW or standard image bytes.
    ///   isRAW: Whether to invoke `CIRAWFilter`.
    ///   identifierHint: Optional Uniform Type Identifier string aiding RAW container detection.
    ///   orientation: Optional PhotoKit `CGImagePropertyOrientation` override.
    ///   maxDimension: Optional longest-edge cap in pixels (`nil` decodes full sensor resolution without mipmaps).
    ///   metalContext: Shared Apple Silicon Metal and Display P3 Core Image context.
    ///   isInteractive: `true` for interactive Loupe zoom/selection (LIFO preemption), `false` for background prefetches (FIFO).
    ///   allowMipmaps: When `false`, skips mipmap allocation and blit generation even for working-resolution textures.
    ///
    /// Returns:
    ///   A Display P3 `.bgr10a2Unorm` (with `.rgba16Float` fallback) `SendableTexture`.
    ///
    /// Throws:
    ///   `RAWDecodeError` if demosaicing or GPU rendering fails, or `CancellationError` if cancelled.
    func decodeGPU(
        from data: Data,
        isRAW: Bool,
        identifierHint: String?,
        orientation: CGImagePropertyOrientation?,
        maxDimension: Int?,
        metalContext: MetalContext,
        isInteractive: Bool,
        allowMipmaps: Bool
    ) async throws -> SendableTexture
}

/// Default Tier 1.5 fast Unified-Memory scrub texture helpers and priority-forwarding defaults for any `RAWDecoder`.
public extension RAWDecoder {
    func decodeGPU(
        from url: URL,
        maxDimension: Int?,
        metalContext: MetalContext,
        isInteractive: Bool
    ) async throws -> SendableTexture {
        try await decodeGPU(from: url, maxDimension: maxDimension, metalContext: metalContext)
    }

    func decodeGPU(
        from url: URL,
        maxDimension: Int?,
        metalContext: MetalContext,
        isInteractive: Bool,
        allowMipmaps: Bool
    ) async throws -> SendableTexture {
        _ = allowMipmaps
        return try await decodeGPU(
            from: url,
            maxDimension: maxDimension,
            metalContext: metalContext,
            isInteractive: isInteractive
        )
    }

    func decodeGPU(
        from url: URL,
        maxDimension: Int? = nil,
        metalContext: MetalContext,
        allowMipmaps: Bool
    ) async throws -> SendableTexture {
        try await decodeGPU(
            from: url,
            maxDimension: maxDimension,
            metalContext: metalContext,
            isInteractive: true,
            allowMipmaps: allowMipmaps
        )
    }

    func decodeGPU(
        from data: Data,
        isRAW: Bool,
        identifierHint: String?,
        orientation: CGImagePropertyOrientation?,
        maxDimension: Int?,
        metalContext: MetalContext,
        isInteractive: Bool
    ) async throws -> SendableTexture {
        try await decodeGPU(
            from: data,
            isRAW: isRAW,
            identifierHint: identifierHint,
            orientation: orientation,
            maxDimension: maxDimension,
            metalContext: metalContext
        )
    }

    func decodeGPU(
        from data: Data,
        isRAW: Bool,
        identifierHint: String?,
        orientation: CGImagePropertyOrientation?,
        maxDimension: Int?,
        metalContext: MetalContext,
        isInteractive: Bool,
        allowMipmaps: Bool
    ) async throws -> SendableTexture {
        _ = allowMipmaps
        return try await decodeGPU(
            from: data,
            isRAW: isRAW,
            identifierHint: identifierHint,
            orientation: orientation,
            maxDimension: maxDimension,
            metalContext: metalContext,
            isInteractive: isInteractive
        )
    }

    func decodeGPU(
        from data: Data,
        isRAW: Bool,
        identifierHint: String? = nil,
        orientation: CGImagePropertyOrientation? = nil,
        maxDimension: Int? = nil,
        metalContext: MetalContext,
        allowMipmaps: Bool
    ) async throws -> SendableTexture {
        try await decodeGPU(
            from: data,
            isRAW: isRAW,
            identifierHint: identifierHint,
            orientation: orientation,
            maxDimension: maxDimension,
            metalContext: metalContext,
            isInteractive: true,
            allowMipmaps: allowMipmaps
        )
    }
    /// Rasterizes a preview `CGImage` directly into Display P3 Unified Memory as a non-mipmapped `.bgra8Unorm` texture.
    ///
    /// Note: Zero GPU command buffers, zero `CIContext` graph overhead, and zero mipmap blits (`< 0.8 ms`).
    ///
    /// Args:
    ///   cgImage: Source preview `CGImage` to rasterize.
    ///   metalContext: Shared Apple Silicon Metal context.
    ///
    /// Returns:
    ///   A non-mipmapped Display P3 `.bgra8Unorm` `SendableTexture` in `.shared` Unified Memory.
    ///
    /// Throws:
    ///   `RAWDecodeError` if dimensions are invalid or Unified Memory texture allocation fails.
    func uploadFastPreview(cgImage: CGImage, metalContext: MetalContext) throws -> SendableTexture {
        try AppleRAWDecoder().uploadFastPreview(cgImage: cgImage, metalContext: metalContext)
    }

    /// Extracts an embedded RAW JPEG / fast thumbnail from a local URL on Apple Silicon P-cores and uploads it
    /// directly into Unified Memory as a non-mipmapped Display P3 `.bgra8Unorm` scrub texture.
    ///
    /// Args:
    ///   url: Local file URL of the RAW or standard image.
    ///   maxPixelSize: Maximum longest-edge dimension in pixels (default `2048`).
    ///   metalContext: Shared Apple Silicon Metal context.
    ///
    /// Returns:
    ///   A non-mipmapped Display P3 `.bgra8Unorm` `SendableTexture` ready for immediate 120 Hz viewport display.
    ///
    /// Throws:
    ///   `RAWDecodeError` if extraction or texture allocation fails, or `CancellationError` if cancelled.
    func decodeFastScrubTexture(
        from url: URL,
        maxPixelSize: Int = 2048,
        metalContext: MetalContext
    ) async throws -> SendableTexture {
        try Task.checkCancellation()
        let preview = try await decodePreview(from: url, maxPixelSize: maxPixelSize)
        try Task.checkCancellation()
        return try uploadFastPreview(cgImage: preview, metalContext: metalContext)
    }

    /// Extracts an embedded RAW JPEG / fast thumbnail from in-memory bytes on Apple Silicon P-cores and uploads it
    /// directly into Unified Memory as a non-mipmapped Display P3 `.bgra8Unorm` scrub texture.
    ///
    /// Args:
    ///   data: Encoded RAW or standard image bytes.
    ///   maxPixelSize: Maximum longest-edge dimension in pixels (default `2048`).
    ///   metalContext: Shared Apple Silicon Metal context.
    ///
    /// Returns:
    ///   A non-mipmapped Display P3 `.bgra8Unorm` `SendableTexture` ready for immediate 120 Hz viewport display.
    ///
    /// Throws:
    ///   `RAWDecodeError` if extraction or texture allocation fails, or `CancellationError` if cancelled.
    func decodeFastScrubTexture(
        from data: Data,
        maxPixelSize: Int = 2048,
        metalContext: MetalContext
    ) async throws -> SendableTexture {
        try Task.checkCancellation()
        let preview = try await decodePreview(from: data, maxPixelSize: maxPixelSize)
        try Task.checkCancellation()
        return try uploadFastPreview(cgImage: preview, metalContext: metalContext)
    }
}

/// Priority-aware concurrency limiter capping active Tier 2 `CIRAWFilter` GPU renders so rapid
/// scrubbing never saturates Unified Memory while interactive zoom/selection requests preempt queued
/// background neighbor prefetches (LIFO for interactive waiters, FIFO for background waiters).
private actor DemosaicConcurrencyGate {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    private let maxConcurrent: Int
    private var activeCount: Int = 0
    private var highPriorityWaiters: [Waiter] = []
    private var lowPriorityWaiters: [Waiter] = []

    /// Creates a bounded concurrency gate.
    ///
    /// Args:
    ///   maxConcurrent: Maximum simultaneous Tier 2 GPU demosaics permitted (default `1`).
    init(maxConcurrent: Int = 1) {
        self.maxConcurrent = max(1, maxConcurrent)
    }

    /// Acquires a permit before starting a Tier 2 GPU demosaic, checking `Task.checkCancellation()`
    /// before granting a slot and aborting queued waiters immediately upon task cancellation.
    ///
    /// Interactive (`highPriority == true`) waiters are resumed LIFO so the most recent zoom or
    /// selection wins immediately; background (`highPriority == false`) waiters are resumed FIFO
    /// only when `highPriorityWaiters` is empty.
    ///
    /// Args:
    ///   highPriority: `true` for interactive Loupe zoom/selection (LIFO), `false` for background prefetches (FIFO).
    ///
    /// Throws:
    ///   `CancellationError` if the calling task is cancelled before a permit is granted.
    func acquire(highPriority: Bool = true) async throws {
        try Task.checkCancellation()
        if activeCount < maxConcurrent {
            activeCount += 1
            return
        }

        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if activeCount < maxConcurrent {
                    activeCount += 1
                    continuation.resume()
                    return
                }
                let waiter = Waiter(id: waiterID, continuation: continuation)
                if highPriority {
                    highPriorityWaiters.append(waiter)
                } else {
                    lowPriorityWaiters.append(waiter)
                }
            }
        } onCancel: {
            Task {
                await self.cancelWaiter(id: waiterID)
            }
        }
    }

    /// Releases an active permit and wakes the most recent interactive waiter (LIFO),
    /// or the oldest background waiter (FIFO) only when no interactive waiters are queued.
    func release() {
        if let next = highPriorityWaiters.popLast() {
            next.continuation.resume()
        } else if !lowPriorityWaiters.isEmpty {
            let next = lowPriorityWaiters.removeFirst()
            next.continuation.resume()
        } else {
            activeCount = max(0, activeCount - 1)
        }
    }

    /// Runs `operation` off the gate's serial actor executor while holding a permit,
    /// guaranteeing permit release when `operation` completes, throws, or cancels.
    ///
    /// Args:
    ///   highPriority: `true` for interactive Loupe zoom/selection (LIFO), `false` for background prefetches (FIFO).
    ///   operation: Async Tier 2 demosaic closure to execute under the concurrency cap.
    ///
    /// Returns:
    ///   The value produced by `operation`.
    ///
    /// Throws:
    ///   `CancellationError` or any error thrown by `operation`.
    nonisolated func withPermit<T: Sendable>(
        highPriority: Bool = true,
        _ operation: @Sendable () async throws -> T
    ) async throws -> T {
        try await acquire(highPriority: highPriority)
        do {
            try Task.checkCancellation()
            let result = try await operation()
            await release()
            return result
        } catch {
            await release()
            throw error
        }
    }

    private func cancelWaiter(id: UUID) {
        if let index = highPriorityWaiters.firstIndex(where: { $0.id == id }) {
            let waiter = highPriorityWaiters.remove(at: index)
            waiter.continuation.resume(throwing: CancellationError())
        } else if let index = lowPriorityWaiters.firstIndex(where: { $0.id == id }) {
            let waiter = lowPriorityWaiters.remove(at: index)
            waiter.continuation.resume(throwing: CancellationError())
        }
    }
}

/// Thread-safe cancellation flag bridging Swift `Task` cancellation into GCD `renderQueue` blocks.
private final class RenderCancellationToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() {
        lock.withLock { cancelled = true }
    }

    func checkCancellation() throws {
        if lock.withLock({ cancelled }) {
            throw CancellationError()
        }
    }
}

/// Native Apple Silicon Multi-Tier RAW decoder:
/// - Tier 1: Uncached P-core embedded RAW JPEG previews via `CGImageSource` (`.userInitiated`).
/// - Tier 1.5: Sub-millisecond Unified-Memory zero-copy Display P3 `.bgra8Unorm` scrub textures (`< 0.8 ms` upload).
/// - Tier 2: Serialized max-1 cancellable 16-bit GPU RAW demosaic via `CIRAWFilter` on `MetalContext.decodeCommandQueue`,
///   preserving smooth responsiveness per `https://developer.apple.com/design/human-interface-guidelines`.
public struct AppleRAWDecoder: RAWDecoder {
    private static let renderQueue = DispatchQueue(
        label: "com.nekrutnikolai.kestrel.raw-render",
        qos: .userInitiated,
        attributes: .concurrent
    )

    private static let demosaicGate = DemosaicConcurrencyGate(maxConcurrent: 1)

    /// Uncached `ImageIO` source dictionary computed dynamically for Swift 6 strict concurrency safety.
    private static var uncachedSourceOptions: CFDictionary {
        [kCGImageSourceShouldCache: false] as CFDictionary
    }

    /// Creates a native Apple Silicon RAW decoder.
    public init() {}

    /// Decodes a Tier 1 fast preview thumbnail from a local RAW or standard image URL on Apple Silicon P-cores.
    ///
    /// Args:
    ///   url: Local file URL to decode.
    ///   maxPixelSize: Longest edge in pixels for the returned preview (default `512`).
    ///
    /// Returns:
    ///   An orientation-corrected `CGImage` preview.
    ///
    /// Throws:
    ///   `RAWDecodeError.unreadableSource` if ImageIO cannot decode the file, or `CancellationError` if cancelled.
    public func decodePreview(from url: URL, maxPixelSize: Int = 512) async throws -> CGImage {
        try await Self.runUserInitiatedDetached {
            try autoreleasepool {
                try Task.checkCancellation()
                guard let source = CGImageSourceCreateWithURL(url as CFURL, Self.uncachedSourceOptions) else {
                    throw RAWDecodeError.unreadableSource
                }
                try Task.checkCancellation()
                return try Self.makeThumbnail(from: source, maxPixelSize: maxPixelSize)
            }
        }
    }

    /// Decodes a Tier 1 fast preview thumbnail from raw file bytes in memory on Apple Silicon P-cores.
    ///
    /// Args:
    ///   data: Encoded RAW or standard image bytes.
    ///   maxPixelSize: Longest edge in pixels for the returned preview (default `512`).
    ///
    /// Returns:
    ///   An orientation-corrected `CGImage` preview.
    ///
    /// Throws:
    ///   `RAWDecodeError.unreadableSource` if ImageIO cannot decode the payload, or `CancellationError` if cancelled.
    public func decodePreview(from data: Data, maxPixelSize: Int = 512) async throws -> CGImage {
        try await Self.runUserInitiatedDetached {
            try autoreleasepool {
                try Task.checkCancellation()
                guard let source = CGImageSourceCreateWithData(data as CFData, Self.uncachedSourceOptions) else {
                    throw RAWDecodeError.unreadableSource
                }
                try Task.checkCancellation()
                return try Self.makeThumbnail(from: source, maxPixelSize: maxPixelSize)
            }
        }
    }

    /// Rasterizes a `CGImage` directly into Display P3 Unified Memory as a non-mipmapped `.bgra8Unorm` texture.
    ///
    /// Note: Writes premultiplied little-endian BGRA pixels directly into an alignment-padded
    /// `.storageModeShared` `MTLBuffer` wrapped zero-copy via `buffer.makeTexture(...)` (with direct
    /// `texture.replace(region:...)` fallback), avoiding GPU command buffers, Core Image graph compilation,
    /// and mipmap blits (`< 0.8 ms` for 2048 px scrub frames).
    ///
    /// Args:
    ///   cgImage: Orientation-corrected `CGImage` preview to rasterize into Unified Memory.
    ///   metalContext: Shared Apple Silicon Metal context.
    ///
    /// Returns:
    ///   A non-mipmapped Display P3 `.bgra8Unorm` `SendableTexture` ready for immediate shader sampling.
    ///
    /// Throws:
    ///   `RAWDecodeError.unreadableSource` if `cgImage` has empty dimensions, or
    ///   `RAWDecodeError.textureAllocationFailed` if Metal buffer/texture allocation fails.
    public func uploadFastPreview(cgImage: CGImage, metalContext: MetalContext) throws -> SendableTexture {
        guard cgImage.width > 0, cgImage.height > 0 else {
            throw RAWDecodeError.unreadableSource
        }
        guard let texture = TextureUploadHelper.makeBGRA8Texture(
            from: cgImage,
            metalContext: metalContext,
            interpolationQuality: .medium,
            mipmapped: false
        ) else {
            throw RAWDecodeError.textureAllocationFailed
        }
        return SendableTexture(texture)
    }

    /// Extracts an embedded RAW JPEG / fast thumbnail from a local file URL at `.userInitiated` priority
    /// (`~3.5–6 ms` without RAW demosaicing) and uploads it directly into Unified Memory via `uploadFastPreview`.
    ///
    /// Args:
    ///   url: Local file URL of the RAW or standard image.
    ///   maxPixelSize: Longest-edge pixel cap for the fast scrub preview (default `2048`).
    ///   metalContext: Shared Apple Silicon Metal context.
    ///
    /// Returns:
    ///   A non-mipmapped Display P3 `.bgra8Unorm` `SendableTexture` in Unified Memory.
    ///
    /// Throws:
    ///   `RAWDecodeError` if thumbnail extraction or Unified Memory upload fails, or `CancellationError` if cancelled.
    public func decodeFastScrubTexture(
        from url: URL,
        maxPixelSize: Int = 2048,
        metalContext: MetalContext
    ) async throws -> SendableTexture {
        try await Self.runUserInitiatedDetached {
            try autoreleasepool {
                try Task.checkCancellation()
                guard let source = CGImageSourceCreateWithURL(url as CFURL, Self.uncachedSourceOptions) else {
                    throw RAWDecodeError.unreadableSource
                }
                try Task.checkCancellation()
                let cgImage = try Self.makeThumbnail(from: source, maxPixelSize: maxPixelSize)
                try Task.checkCancellation()
                return try self.uploadFastPreview(cgImage: cgImage, metalContext: metalContext)
            }
        }
    }

    /// Extracts an embedded RAW JPEG / fast thumbnail from in-memory bytes at `.userInitiated` priority
    /// (`~3.5–6 ms` without RAW demosaicing) and uploads it directly into Unified Memory via `uploadFastPreview`.
    ///
    /// Args:
    ///   data: Encoded RAW or standard image bytes.
    ///   maxPixelSize: Longest-edge pixel cap for the fast scrub preview (default `2048`).
    ///   metalContext: Shared Apple Silicon Metal context.
    ///
    /// Returns:
    ///   A non-mipmapped Display P3 `.bgra8Unorm` `SendableTexture` in Unified Memory.
    ///
    /// Throws:
    ///   `RAWDecodeError` if thumbnail extraction or Unified Memory upload fails, or `CancellationError` if cancelled.
    public func decodeFastScrubTexture(
        from data: Data,
        maxPixelSize: Int = 2048,
        metalContext: MetalContext
    ) async throws -> SendableTexture {
        try await Self.runUserInitiatedDetached {
            try autoreleasepool {
                try Task.checkCancellation()
                guard let source = CGImageSourceCreateWithData(data as CFData, Self.uncachedSourceOptions) else {
                    throw RAWDecodeError.unreadableSource
                }
                try Task.checkCancellation()
                let cgImage = try Self.makeThumbnail(from: source, maxPixelSize: maxPixelSize)
                try Task.checkCancellation()
                return try self.uploadFastPreview(cgImage: cgImage, metalContext: metalContext)
            }
        }
    }

    /// Performs Tier 2 10-bit Display P3 GPU RAW demosaic (or direct image decode) from a file URL.
    ///
    /// Note: Serialized via `DemosaicConcurrencyGate(maxConcurrent: 1)` on `MetalContext.decodeCommandQueue`
    /// with interactive LIFO priority (`isInteractive: true`), generating mipmaps for working `#4k` textures
    /// while skipping mipmaps for full-sensor `#full` zoom textures to cut 40 MP memory `2.9×` (`458 -> 152 MiB`)
    /// per Apple's Human Interface Guidelines (`https://developer.apple.com/design/human-interface-guidelines`).
    ///
    /// Args:
    ///   url: Local file URL of the RAW or standard image.
    ///   maxDimension: Optional longest-edge cap in pixels (`nil` decodes full sensor resolution without mipmaps).
    ///   metalContext: Shared Apple Silicon Metal and Display P3 Core Image context.
    ///
    /// Returns:
    ///   A Display P3 `.bgr10a2Unorm` (with `.rgba16Float` fallback) `SendableTexture`.
    ///
    /// Throws:
    ///   `RAWDecodeError` if reading, demosaicing, or Metal texture rendering fails, or `CancellationError` if cancelled.
    public func decodeGPU(from url: URL, maxDimension: Int? = nil, metalContext: MetalContext) async throws -> SendableTexture {
        try await decodeGPU(from: url, maxDimension: maxDimension, metalContext: metalContext, isInteractive: true)
    }

    /// Performs Tier 2 10-bit Display P3 GPU RAW demosaic (or direct image decode) from a file URL
    /// with explicit interactive (LIFO) vs. background prefetch (FIFO) gate priority.
    ///
    /// Args:
    ///   url: Local file URL of the RAW or standard image.
    ///   maxDimension: Optional longest-edge cap in pixels (`nil` decodes full sensor resolution without mipmaps).
    ///   metalContext: Shared Apple Silicon Metal and Display P3 Core Image context.
    ///   isInteractive: `true` for interactive Loupe zoom/selection (LIFO), `false` for background prefetches (FIFO).
    ///
    /// Returns:
    ///   A Display P3 `.bgr10a2Unorm` (with `.rgba16Float` fallback) `SendableTexture`.
    ///
    /// Throws:
    ///   `RAWDecodeError` if reading, demosaicing, or Metal texture rendering fails, or `CancellationError` if cancelled.
    public func decodeGPU(
        from url: URL,
        maxDimension: Int? = nil,
        metalContext: MetalContext,
        isInteractive: Bool
    ) async throws -> SendableTexture {
        try await decodeGPU(
            from: url,
            maxDimension: maxDimension,
            metalContext: metalContext,
            isInteractive: isInteractive,
            allowMipmaps: true
        )
    }

    /// Performs Tier 2 10-bit Display P3 GPU RAW demosaic (or direct image decode) from a file URL
    /// with explicit interactive (LIFO) vs. background prefetch (FIFO) gate priority and mipmap control.
    ///
    /// Args:
    ///   url: Local file URL of the RAW or standard image.
    ///   maxDimension: Optional longest-edge cap in pixels (`nil` decodes full sensor resolution without mipmaps).
    ///   metalContext: Shared Apple Silicon Metal and Display P3 Core Image context.
    ///   isInteractive: `true` for interactive Loupe zoom/selection (LIFO), `false` for background prefetches (FIFO).
    ///   allowMipmaps: When `false`, disables mipmap allocation/generation to save ~33% GPU RAM.
    ///
    /// Returns:
    ///   A Display P3 `.bgr10a2Unorm` (with `.rgba16Float` fallback) `SendableTexture`.
    ///
    /// Throws:
    ///   `RAWDecodeError` if reading, demosaicing, or Metal texture rendering fails, or `CancellationError` if cancelled.
    public func decodeGPU(
        from url: URL,
        maxDimension: Int? = nil,
        metalContext: MetalContext,
        isInteractive: Bool,
        allowMipmaps: Bool
    ) async throws -> SendableTexture {
        try Task.checkCancellation()
        let isFullSensor = (maxDimension == nil || (maxDimension ?? 0) <= 0)
        let wantMipmaps = allowMipmaps && !isFullSensor
        return try await Self.demosaicGate.withPermit(highPriority: isInteractive) {
            try Task.checkCancellation()
            let (box, shouldMipmap) = try await self.renderSourceToTextureAsync(
                maxDimension: maxDimension,
                mipmapped: wantMipmaps,
                metalContext: metalContext
            ) {
                let isRAW = EXIFExtractor.isRAWURL(url)
                if isRAW {
                    try Task.checkCancellation()
                    if let rawFilter = CIRAWFilter(imageURL: url) {
                        Self.configureScaleFactor(on: rawFilter, maxDimension: maxDimension)
                        guard let output = rawFilter.outputImage else {
                            throw RAWDecodeError.demosaicFailed
                        }
                        return output
                    } else if let direct = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]) {
                        return direct
                    } else {
                        throw RAWDecodeError.unreadableSource
                    }
                } else if let direct = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]) {
                    return direct
                } else {
                    throw RAWDecodeError.unreadableSource
                }
            }
            if shouldMipmap {
                try Task.checkCancellation()
                try await self.generateMipmapsAsync(for: box, metalContext: metalContext)
            }
            return box
        }
    }

    /// Performs Tier 2 10-bit Display P3 GPU RAW demosaic from raw bytes into an `MTLTexture`.
    ///
    /// Args:
    ///   data: Original RAW or standard image bytes.
    ///   isRAW: Whether to invoke `CIRAWFilter`.
    ///   identifierHint: Optional Uniform Type Identifier string for RAW format disambiguation.
    ///   orientation: Optional PhotoKit `CGImagePropertyOrientation` to apply when container headers omit it.
    ///   maxDimension: Optional longest-edge cap in pixels (`nil` decodes full sensor resolution without mipmaps).
    ///   metalContext: Shared Apple Silicon Metal and Display P3 Core Image context.
    ///
    /// Returns:
    ///   A Display P3 `.bgr10a2Unorm` (with `.rgba16Float` fallback) `SendableTexture`.
    ///
    /// Throws:
    ///   `RAWDecodeError` if decoding or Metal texture rendering fails, or `CancellationError` if cancelled.
    public func decodeGPU(
        from data: Data,
        isRAW: Bool,
        identifierHint: String? = nil,
        orientation: CGImagePropertyOrientation? = nil,
        maxDimension: Int? = nil,
        metalContext: MetalContext
    ) async throws -> SendableTexture {
        try await decodeGPU(
            from: data,
            isRAW: isRAW,
            identifierHint: identifierHint,
            orientation: orientation,
            maxDimension: maxDimension,
            metalContext: metalContext,
            isInteractive: true
        )
    }

    /// Performs Tier 2 10-bit Display P3 GPU RAW demosaic from raw bytes with explicit interactive (LIFO)
    /// vs. background prefetch (FIFO) gate priority.
    ///
    /// Args:
    ///   data: Original RAW or standard image bytes.
    ///   isRAW: Whether to invoke `CIRAWFilter`.
    ///   identifierHint: Optional Uniform Type Identifier string for RAW format disambiguation.
    ///   orientation: Optional PhotoKit `CGImagePropertyOrientation` to apply when container headers omit it.
    ///   maxDimension: Optional longest-edge cap in pixels (`nil` decodes full sensor resolution without mipmaps).
    ///   metalContext: Shared Apple Silicon Metal and Display P3 Core Image context.
    ///   isInteractive: `true` for interactive Loupe zoom/selection (LIFO), `false` for background prefetches (FIFO).
    ///
    /// Returns:
    ///   A Display P3 `.bgr10a2Unorm` (with `.rgba16Float` fallback) `SendableTexture`.
    ///
    /// Throws:
    ///   `RAWDecodeError` if decoding or Metal texture rendering fails, or `CancellationError` if cancelled.
    public func decodeGPU(
        from data: Data,
        isRAW: Bool,
        identifierHint: String? = nil,
        orientation: CGImagePropertyOrientation? = nil,
        maxDimension: Int? = nil,
        metalContext: MetalContext,
        isInteractive: Bool
    ) async throws -> SendableTexture {
        try await decodeGPU(
            from: data,
            isRAW: isRAW,
            identifierHint: identifierHint,
            orientation: orientation,
            maxDimension: maxDimension,
            metalContext: metalContext,
            isInteractive: isInteractive,
            allowMipmaps: true
        )
    }

    /// Performs Tier 2 10-bit Display P3 GPU RAW demosaic from raw bytes with explicit interactive (LIFO)
    /// vs. background prefetch (FIFO) gate priority and mipmap control.
    ///
    /// Args:
    ///   data: Original RAW or standard image bytes.
    ///   isRAW: Whether to invoke `CIRAWFilter`.
    ///   identifierHint: Optional Uniform Type Identifier string for RAW format disambiguation.
    ///   orientation: Optional PhotoKit `CGImagePropertyOrientation` to apply when container headers omit it.
    ///   maxDimension: Optional longest-edge cap in pixels (`nil` decodes full sensor resolution without mipmaps).
    ///   metalContext: Shared Apple Silicon Metal and Display P3 Core Image context.
    ///   isInteractive: `true` for interactive Loupe zoom/selection (LIFO), `false` for background prefetches (FIFO).
    ///   allowMipmaps: When `false`, disables mipmap allocation/generation to save ~33% GPU RAM.
    ///
    /// Returns:
    ///   A Display P3 `.bgr10a2Unorm` (with `.rgba16Float` fallback) `SendableTexture`.
    ///
    /// Throws:
    ///   `RAWDecodeError` if decoding or Metal texture rendering fails, or `CancellationError` if cancelled.
    public func decodeGPU(
        from data: Data,
        isRAW: Bool,
        identifierHint: String? = nil,
        orientation: CGImagePropertyOrientation? = nil,
        maxDimension: Int? = nil,
        metalContext: MetalContext,
        isInteractive: Bool,
        allowMipmaps: Bool
    ) async throws -> SendableTexture {
        try Task.checkCancellation()
        let isFullSensor = (maxDimension == nil || (maxDimension ?? 0) <= 0)
        let wantMipmaps = allowMipmaps && !isFullSensor
        return try await Self.demosaicGate.withPermit(highPriority: isInteractive) {
            try Task.checkCancellation()
            let (box, shouldMipmap) = try await self.renderSourceToTextureAsync(
                maxDimension: maxDimension,
                mipmapped: wantMipmaps,
                metalContext: metalContext
            ) {
                if isRAW {
                    try Task.checkCancellation()
                    if let rawFilter = CIRAWFilter(imageData: data, identifierHint: identifierHint) {
                        Self.configureScaleFactor(on: rawFilter, maxDimension: maxDimension)
                        guard let output = rawFilter.outputImage else {
                            throw RAWDecodeError.demosaicFailed
                        }
                        // CIRAWFilter already applies embedded EXIF orientation; avoid double-rotating PhotoKit RAWs.
                        return output
                    } else if var direct = CIImage(
                        data: data,
                        options: [.applyOrientationProperty: orientation == nil]
                    ) {
                        if let orientation, orientation != .up {
                            direct = direct.oriented(orientation)
                        }
                        return direct
                    } else {
                        throw RAWDecodeError.unreadableSource
                    }
                } else if var direct = CIImage(
                    data: data,
                    options: [.applyOrientationProperty: orientation == nil]
                ) {
                    if let orientation, orientation != .up {
                        direct = direct.oriented(orientation)
                    }
                    return direct
                } else {
                    throw RAWDecodeError.unreadableSource
                }
            }
            if shouldMipmap {
                try Task.checkCancellation()
                try await self.generateMipmapsAsync(for: box, metalContext: metalContext)
            }
            return box
        }
    }

    /// Uploads an existing Tier 1 `CGImage` preview into a mipmapped Display P3 `.bgr10a2Unorm`
    /// (with `.rgba16Float` fallback) Metal texture on `MetalContext.decodeCommandQueue`.
    ///
    /// Note: Serialized through `demosaicGate` so concurrent `CIContext` uploads never contend
    /// with active Tier 2 RAW demosaic passes or `clearCoreImageCaches()`. Preserves full mipmap
    /// generation (`mipmapLevelCount > 1`) for trilinear minification quality and Check #9 LRU
    /// texture-budget verification. For sub-millisecond scrub transitions without mipmap overhead,
    /// prefer `uploadFastPreview(cgImage:metalContext:)`.
    ///
    /// Args:
    ///   cgImage: Preview `CGImage` to upload.
    ///   metalContext: Shared Apple Silicon Metal context.
    ///
    /// Returns:
    ///   A mipmapped Display P3 `SendableTexture`.
    ///
    /// Throws:
    ///   `RAWDecodeError` if GPU upload fails, or `CancellationError` if cancelled.
    public func upload(cgImage: CGImage, metalContext: MetalContext) async throws -> SendableTexture {
        try Task.checkCancellation()
        return try await Self.demosaicGate.withPermit(highPriority: true) {
            try Task.checkCancellation()
            let (box, shouldMipmap) = try await self.renderSourceToTextureAsync(
                maxDimension: nil,
                mipmapped: true,
                metalContext: metalContext
            ) {
                CIImage(cgImage: cgImage)
            }
            if shouldMipmap {
                try Task.checkCancellation()
                try await self.generateMipmapsAsync(for: box, metalContext: metalContext)
            }
            return box
        }
    }

    /// Executes a synchronous throwing closure on a `.userInitiated` detached task while propagating
    /// structured cancellation from the awaiting parent `Task`.
    private static func runUserInitiatedDetached<T: Sendable>(
        _ operation: @Sendable @escaping () throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        let task = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            return try operation()
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private static func configureScaleFactor(on rawFilter: CIRAWFilter, maxDimension: Int?) {
        rawFilter.isDraftModeEnabled = false
        guard let maxDim = maxDimension, maxDim > 0 else {
            rawFilter.scaleFactor = 1.0
            return
        }
        let native = rawFilter.nativeSize
        let maxSide = max(native.width, native.height)
        if maxSide > CGFloat(maxDim) {
            rawFilter.scaleFactor = max(0.125, min(1.0, Float(CGFloat(maxDim) / maxSide)))
        } else {
            rawFilter.scaleFactor = 1.0
        }
    }

    private static func makeThumbnail(from source: CGImageSource, maxPixelSize: Int) throws -> CGImage {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCache: false,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        if let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
            return thumb
        }
        if let full = CGImageSourceCreateImageAtIndex(source, 0, Self.uncachedSourceOptions) {
            return full
        }
        throw RAWDecodeError.unreadableSource
    }

    /// Builds, renders, and immediately releases `CIImage` / `CIRAWFilter` graphs inside an isolated
    /// coroutine frame and `autoreleasepool` before returning `(box, shouldMipmap)` for mipmap generation.
    private func renderSourceToTextureAsync(
        maxDimension: Int?,
        mipmapped: Bool,
        metalContext: MetalContext,
        makeCIImage: () throws -> CIImage
    ) async throws -> (box: SendableTexture, shouldMipmap: Bool) {
        try Task.checkCancellation()

        var preparedImage: CIImage?
        let width: Int
        let height: Int
        (preparedImage, width, height) = try autoreleasepool {
            var ciImage: CIImage? = try makeCIImage()
            guard var image = ciImage else {
                throw RAWDecodeError.unreadableSource
            }
            ciImage = nil

            let initialExtent = image.extent
            guard !initialExtent.isEmpty,
                  !initialExtent.isNull,
                  !initialExtent.isInfinite,
                  initialExtent.origin.x.isFinite,
                  initialExtent.origin.y.isFinite,
                  initialExtent.width.isFinite,
                  initialExtent.height.isFinite,
                  initialExtent.width > 0,
                  initialExtent.height > 0 else {
                throw RAWDecodeError.unreadableSource
            }

            let origin = initialExtent.origin
            if origin != .zero {
                image = image.transformed(by: CGAffineTransform(translationX: -origin.x, y: -origin.y))
            }

            let maxMetalDim = TextureUploadHelper.maxMetalTextureDimension
            let clampedMaxDim: Int
            if let maxDim = maxDimension, maxDim > 0 {
                clampedMaxDim = min(maxDim, maxMetalDim)
            } else {
                clampedMaxDim = maxMetalDim
            }
            let maxSide = max(image.extent.width, image.extent.height)
            guard maxSide.isFinite, maxSide > 0 else {
                throw RAWDecodeError.unreadableSource
            }
            if maxSide > CGFloat(clampedMaxDim) {
                let scale = CGFloat(clampedMaxDim) / maxSide
                image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            }

            let finalExtent = image.extent
            guard !finalExtent.isEmpty,
                  !finalExtent.isInfinite,
                  finalExtent.width.isFinite,
                  finalExtent.height.isFinite,
                  finalExtent.width > 0,
                  finalExtent.height > 0 else {
                throw RAWDecodeError.unreadableSource
            }
            let w = max(1, min(maxMetalDim, Int(finalExtent.width.rounded())))
            let h = max(1, min(maxMetalDim, Int(finalExtent.height.rounded())))
            return (image, w, h)
        }
        defer { preparedImage = nil }

        let shouldMipmap = mipmapped && width >= 4 && height >= 4

        // Check cancellation immediately before allocating large GPU textures.
        try Task.checkCancellation()

        // Prefer 10-bit Display P3 `.bgr10a2Unorm` (4 bytes/px, 2.9× smaller than mipmapped `.rgba16Float`
        // for 40 MP `#full` zoom textures: 152 MiB vs 458 MiB), falling back to `.rgba16Float` only if needed.
        let primaryDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgr10a2Unorm,
            width: width,
            height: height,
            mipmapped: shouldMipmap
        )
        primaryDesc.usage = [.shaderRead, .shaderWrite]
        primaryDesc.storageMode = .private

        let texture: MTLTexture
        if let bgr10Texture = metalContext.device.makeTexture(descriptor: primaryDesc) {
            texture = bgr10Texture
        } else {
            let fallbackDesc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba16Float,
                width: width,
                height: height,
                mipmapped: shouldMipmap
            )
            fallbackDesc.usage = [.shaderRead, .shaderWrite]
            fallbackDesc.storageMode = .private
            guard let fallbackTexture = metalContext.device.makeTexture(descriptor: fallbackDesc) else {
                throw RAWDecodeError.textureAllocationFailed
            }
            texture = fallbackTexture
        }

        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let box = SendableTexture(texture)
        guard let transferredImage = preparedImage else {
            throw RAWDecodeError.unreadableSource
        }
        // Clear coroutine-frame reference immediately so `renderQueue`'s `autoreleasepool` holds the last reference.
        preparedImage = nil

        try Task.checkCancellation()
        let cancelToken = RenderCancellationToken()
        if Task.isCancelled {
            cancelToken.cancel()
        }

        // Pass `commandBuffer: nil` per Apple's CIRenderDestination guidance so multi-pass RAW
        // pipelines recycle transient Metal heap allocations on `MetalContext.decodeCommandQueue`,
        // and wait on a dedicated GCD queue so Swift Concurrency cooperative threads are never blocked.
        try await Self.enqueueCIRender(
            image: transferredImage,
            bounds: bounds,
            width: width,
            height: height,
            box: box,
            metalContext: metalContext,
            cancelToken: cancelToken
        )

        return (box, shouldMipmap)
    }

    private static func enqueueCIRender(
        image: CIImage,
        bounds: CGRect,
        width: Int,
        height: Int,
        box: SendableTexture,
        metalContext: MetalContext,
        cancelToken: RenderCancellationToken
    ) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                Self.renderQueue.async {
                    let activeCIContext = metalContext.ciContext
                    let result: Result<Void, Error> = autoreleasepool {
                        defer {
                            metalContext.clearCoreImageCaches()
                        }
                        do {
                            try cancelToken.checkCancellation()
                            let destination = CIRenderDestination(
                                width: width,
                                height: height,
                                pixelFormat: box.texture.pixelFormat,
                                commandBuffer: nil,
                                mtlTextureProvider: { box.texture }
                            )
                            destination.colorSpace = metalContext.displayP3ColorSpace
                            destination.isFlipped = true

                            try cancelToken.checkCancellation()
                            let task = try activeCIContext.startTask(
                                toRender: image,
                                from: bounds,
                                to: destination,
                                at: .zero
                            )
                            _ = try task.waitUntilCompleted()
                            return .success(())
                        } catch is CancellationError {
                            return .failure(CancellationError())
                        } catch {
                            return .failure(RAWDecodeError.gpuRenderFailed(error.localizedDescription))
                        }
                    }
                    continuation.resume(with: result)
                }
            }
        } onCancel: {
            cancelToken.cancel()
        }
    }

    private func generateMipmapsAsync(for box: SendableTexture, metalContext: MetalContext) async throws {
        guard let commandBuffer = metalContext.decodeCommandQueue.makeCommandBuffer(),
              let blit = commandBuffer.makeBlitCommandEncoder() else {
            throw RAWDecodeError.gpuRenderFailed("Unable to encode mipmap blit command")
        }
        commandBuffer.label = "Kestrel.DecodeMipmapBlit"
        blit.generateMipmaps(for: box.texture)
        blit.endEncoding()

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            commandBuffer.addCompletedHandler { cb in
                if cb.status == .error || cb.error != nil {
                    let msg = cb.error?.localizedDescription ?? "Unknown Metal blit error"
                    continuation.resume(throwing: RAWDecodeError.gpuRenderFailed(msg))
                } else {
                    continuation.resume()
                }
            }
            commandBuffer.commit()
        }
    }
}
