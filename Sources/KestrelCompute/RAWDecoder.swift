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

    /// Demosaics or decodes a local image URL on GPU into a mipmapped Display P3 `MTLTexture`.
    ///
    /// Args:
    ///   url: Local file URL of the RAW or standard image.
    ///   maxDimension: Optional longest-edge cap in pixels (`nil` decodes full sensor resolution).
    ///   metalContext: Shared Apple Silicon Metal and Display P3 Core Image context.
    ///
    /// Returns:
    ///   A mipmapped Display P3 `.rgba16Float` `SendableTexture`.
    ///
    /// Throws:
    ///   `RAWDecodeError` if demosaicing or GPU rendering fails, or `CancellationError` if cancelled.
    func decodeGPU(from url: URL, maxDimension: Int?, metalContext: MetalContext) async throws -> SendableTexture

    /// Demosaics or decodes in-memory image bytes on GPU into a mipmapped Display P3 `MTLTexture`.
    ///
    /// Args:
    ///   data: Original RAW or standard image bytes.
    ///   isRAW: Whether to invoke `CIRAWFilter`.
    ///   identifierHint: Optional Uniform Type Identifier string aiding RAW container detection.
    ///   orientation: Optional PhotoKit `CGImagePropertyOrientation` override.
    ///   maxDimension: Optional longest-edge cap in pixels (`nil` decodes full sensor resolution).
    ///   metalContext: Shared Apple Silicon Metal and Display P3 Core Image context.
    ///
    /// Returns:
    ///   A mipmapped Display P3 `.rgba16Float` `SendableTexture`.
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
}

/// Default Tier 1.5 fast Unified-Memory scrub texture helpers for any `RAWDecoder`.
public extension RAWDecoder {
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

/// Concurrency limiter capping active Tier 2 `CIRAWFilter` GPU renders so rapid scrubbing
/// never saturates Unified Memory with unbounded 119 MB `.rgba16Float` texture allocations.
private actor DemosaicConcurrencyGate {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    private let maxConcurrent: Int
    private var activeCount: Int = 0
    private var waiters: [Waiter] = []

    /// Creates a bounded concurrency gate.
    ///
    /// Args:
    ///   maxConcurrent: Maximum simultaneous Tier 2 GPU demosaics permitted (default `2`).
    init(maxConcurrent: Int = 2) {
        self.maxConcurrent = max(1, maxConcurrent)
    }

    /// Acquires a permit before starting a Tier 2 GPU demosaic, checking `Task.checkCancellation()`
    /// before granting a slot and aborting queued waiters immediately upon task cancellation.
    ///
    /// Throws:
    ///   `CancellationError` if the calling task is cancelled before a permit is granted.
    func acquire() async throws {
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
                waiters.append(Waiter(id: waiterID, continuation: continuation))
            }
        } onCancel: {
            Task {
                await self.cancelWaiter(id: waiterID)
            }
        }
    }

    /// Releases an active permit and wakes the next FIFO waiter if any are queued.
    func release() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.continuation.resume()
        } else {
            activeCount = max(0, activeCount - 1)
        }
    }

    /// Runs `operation` off the gate's serial actor executor while holding a permit,
    /// guaranteeing permit release when `operation` completes, throws, or cancels.
    ///
    /// Args:
    ///   operation: Async Tier 2 demosaic closure to execute under the concurrency cap.
    ///
    /// Returns:
    ///   The value produced by `operation`.
    ///
    /// Throws:
    ///   `CancellationError` or any error thrown by `operation`.
    nonisolated func withPermit<T: Sendable>(
        _ operation: @Sendable () async throws -> T
    ) async throws -> T {
        try await acquire()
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
        if let index = waiters.firstIndex(where: { $0.id == id }) {
            let waiter = waiters.remove(at: index)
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
/// - Tier 1: P-core embedded RAW JPEG previews via `CGImageSource` (`.userInitiated`).
/// - Tier 1.5: Sub-millisecond Unified-Memory zero-copy Display P3 `.bgra8Unorm` scrub textures (`< 0.8 ms` upload).
/// - Tier 2: Bounded max-2 cancellable 16-bit GPU RAW demosaic via `CIRAWFilter` on `MetalContext.decodeCommandQueue`.
public struct AppleRAWDecoder: RAWDecoder {
    private static let renderQueue = DispatchQueue(
        label: "com.nekrutnikolai.kestrel.raw-render",
        qos: .userInitiated,
        attributes: .concurrent
    )

    private static let demosaicGate = DemosaicConcurrencyGate(maxConcurrent: 2)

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
            try Task.checkCancellation()
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
                throw RAWDecodeError.unreadableSource
            }
            try Task.checkCancellation()
            return try Self.makeThumbnail(from: source, maxPixelSize: maxPixelSize)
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
            try Task.checkCancellation()
            guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
                throw RAWDecodeError.unreadableSource
            }
            try Task.checkCancellation()
            return try Self.makeThumbnail(from: source, maxPixelSize: maxPixelSize)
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
        let srcWidth = cgImage.width
        let srcHeight = cgImage.height
        guard srcWidth > 0, srcHeight > 0 else {
            throw RAWDecodeError.unreadableSource
        }

        let maxMetalDim = 16_384
        let width: Int
        let height: Int
        if max(srcWidth, srcHeight) > maxMetalDim {
            let scale = Double(maxMetalDim) / Double(max(srcWidth, srcHeight))
            width = max(1, Int((Double(srcWidth) * scale).rounded()))
            height = max(1, Int((Double(srcHeight) * scale).rounded()))
        } else {
            width = srcWidth
            height = srcHeight
        }

        let device = metalContext.device
        let linearAlign = device.minimumLinearTextureAlignment(for: .bgra8Unorm)
        let bufferAlign = device.minimumTextureBufferAlignment(for: .bgra8Unorm)
        let rowAlignment = max(64, max(linearAlign, bufferAlign))
        let unalignedRowBytes = width * 4
        let rowBytes = ((unalignedRowBytes + rowAlignment - 1) / rowAlignment) * rowAlignment
        let imageBytes = rowBytes * height
        let pageSize = max(4_096, Int(getpagesize()))
        let alignedBufferLength = ((imageBytes + pageSize - 1) / pageSize) * pageSize

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.usage = .shaderRead
        desc.storageMode = .shared

        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue

        if let sharedBuffer = device.makeBuffer(length: alignedBufferLength, options: .storageModeShared) {
            let ptr = sharedBuffer.contents()
            guard let ctx = CGContext(
                data: ptr,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: rowBytes,
                space: metalContext.displayP3ColorSpace,
                bitmapInfo: bitmapInfo
            ) else {
                throw RAWDecodeError.textureAllocationFailed
            }
            ctx.interpolationQuality = .medium
            ctx.setBlendMode(.copy)
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

            if let zeroCopyTexture = sharedBuffer.makeTexture(
                descriptor: desc,
                offset: 0,
                bytesPerRow: rowBytes
            ) {
                return SendableTexture(zeroCopyTexture)
            }

            guard let texture = device.makeTexture(descriptor: desc) else {
                throw RAWDecodeError.textureAllocationFailed
            }
            texture.replace(
                region: MTLRegionMake2D(0, 0, width, height),
                mipmapLevel: 0,
                withBytes: ptr,
                bytesPerRow: rowBytes
            )
            return SendableTexture(texture)
        }

        // Fallback Unified Memory upload if page-aligned MTLBuffer allocation is unavailable.
        guard let texture = device.makeTexture(descriptor: desc) else {
            throw RAWDecodeError.textureAllocationFailed
        }
        var staging = [UInt8](repeating: 0, count: imageBytes)
        try staging.withUnsafeMutableBytes { rawBuf in
            guard let baseAddress = rawBuf.baseAddress,
                  let ctx = CGContext(
                      data: baseAddress,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: rowBytes,
                      space: metalContext.displayP3ColorSpace,
                      bitmapInfo: bitmapInfo
                  ) else {
                throw RAWDecodeError.textureAllocationFailed
            }
            ctx.interpolationQuality = .medium
            ctx.setBlendMode(.copy)
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            texture.replace(
                region: MTLRegionMake2D(0, 0, width, height),
                mipmapLevel: 0,
                withBytes: baseAddress,
                bytesPerRow: rowBytes
            )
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
            try Task.checkCancellation()
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
                throw RAWDecodeError.unreadableSource
            }
            try Task.checkCancellation()
            let cgImage = try Self.makeThumbnail(from: source, maxPixelSize: maxPixelSize)
            try Task.checkCancellation()
            return try self.uploadFastPreview(cgImage: cgImage, metalContext: metalContext)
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
            try Task.checkCancellation()
            guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
                throw RAWDecodeError.unreadableSource
            }
            try Task.checkCancellation()
            let cgImage = try Self.makeThumbnail(from: source, maxPixelSize: maxPixelSize)
            try Task.checkCancellation()
            return try self.uploadFastPreview(cgImage: cgImage, metalContext: metalContext)
        }
    }

    /// Performs Tier 2 16-bit GPU RAW demosaic (or direct image decode) from a file URL into a mipmapped `MTLTexture`.
    ///
    /// Note: Gated to at most 2 concurrent renders via `DemosaicConcurrencyGate` and executed on
    /// `MetalContext.decodeCommandQueue` with granular cancellation checkpoints so rapid scrubbing
    /// aborts stale requests before allocating `.rgba16Float` GPU textures.
    ///
    /// Args:
    ///   url: Local file URL of the RAW or standard image.
    ///   maxDimension: Optional longest-edge cap in pixels (`nil` decodes full sensor resolution).
    ///   metalContext: Shared Apple Silicon Metal and Display P3 Core Image context.
    ///
    /// Returns:
    ///   A mipmapped Display P3 `.rgba16Float` `SendableTexture`.
    ///
    /// Throws:
    ///   `RAWDecodeError` if reading, demosaicing, or Metal texture rendering fails, or `CancellationError` if cancelled.
    public func decodeGPU(from url: URL, maxDimension: Int? = nil, metalContext: MetalContext) async throws -> SendableTexture {
        try Task.checkCancellation()
        return try await Self.demosaicGate.withPermit {
            try Task.checkCancellation()
            let isRAW = EXIFExtractor.isRAWURL(url)
            let ciImage: CIImage
            if isRAW {
                try Task.checkCancellation()
                if let rawFilter = CIRAWFilter(imageURL: url) {
                    Self.configureScaleFactor(on: rawFilter, maxDimension: maxDimension)
                    guard let output = rawFilter.outputImage else {
                        throw RAWDecodeError.demosaicFailed
                    }
                    ciImage = output
                } else if let direct = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]) {
                    ciImage = direct
                } else {
                    throw RAWDecodeError.unreadableSource
                }
            } else if let direct = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]) {
                ciImage = direct
            } else {
                throw RAWDecodeError.unreadableSource
            }
            return try await self.renderAsync(ciImage: ciImage, maxDimension: maxDimension, metalContext: metalContext)
        }
    }

    /// Performs Tier 2 16-bit GPU RAW demosaic from raw bytes into a mipmapped Display P3 `MTLTexture`.
    ///
    /// Note: Gated to at most 2 concurrent renders via `DemosaicConcurrencyGate` and executed on
    /// `MetalContext.decodeCommandQueue` with granular cancellation checkpoints so rapid scrubbing
    /// aborts stale requests before allocating `.rgba16Float` GPU textures.
    ///
    /// Args:
    ///   data: Original RAW or standard image bytes.
    ///   isRAW: Whether to invoke `CIRAWFilter`.
    ///   identifierHint: Optional Uniform Type Identifier string for RAW format disambiguation.
    ///   orientation: Optional PhotoKit `CGImagePropertyOrientation` to apply when container headers omit it.
    ///   maxDimension: Optional longest-edge cap in pixels.
    ///   metalContext: Shared Apple Silicon Metal and Display P3 Core Image context.
    ///
    /// Returns:
    ///   A mipmapped Display P3 `.rgba16Float` `SendableTexture`.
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
        try Task.checkCancellation()
        return try await Self.demosaicGate.withPermit {
            try Task.checkCancellation()
            var ciImage: CIImage
            if isRAW {
                try Task.checkCancellation()
                if let rawFilter = CIRAWFilter(imageData: data, identifierHint: identifierHint) {
                    Self.configureScaleFactor(on: rawFilter, maxDimension: maxDimension)
                    guard let output = rawFilter.outputImage else {
                        throw RAWDecodeError.demosaicFailed
                    }
                    ciImage = output
                    if let orientation, orientation != .up {
                        ciImage = ciImage.oriented(orientation)
                    }
                } else if var direct = CIImage(
                    data: data,
                    options: [.applyOrientationProperty: orientation == nil]
                ) {
                    if let orientation, orientation != .up {
                        direct = direct.oriented(orientation)
                    }
                    ciImage = direct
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
                ciImage = direct
            } else {
                throw RAWDecodeError.unreadableSource
            }
            return try await self.renderAsync(ciImage: ciImage, maxDimension: maxDimension, metalContext: metalContext)
        }
    }

    /// Uploads an existing Tier 1 `CGImage` preview into a mipmapped Display P3 `.rgba16Float` Metal texture
    /// on `MetalContext.decodeCommandQueue`.
    ///
    /// Note: Preserves full mipmap generation (`mipmapLevelCount > 1`) for trilinear minification quality
    /// and Check #9 LRU texture-budget verification. For sub-millisecond scrub transitions without mipmap
    /// overhead, prefer `uploadFastPreview(cgImage:metalContext:)`.
    ///
    /// Args:
    ///   cgImage: Preview `CGImage` to upload.
    ///   metalContext: Shared Apple Silicon Metal context.
    ///
    /// Returns:
    ///   A mipmapped Display P3 `.rgba16Float` `SendableTexture`.
    ///
    /// Throws:
    ///   `RAWDecodeError` if GPU upload fails, or `CancellationError` if cancelled.
    public func upload(cgImage: CGImage, metalContext: MetalContext) async throws -> SendableTexture {
        let ciImage = CIImage(cgImage: cgImage)
        return try await renderAsync(ciImage: ciImage, maxDimension: nil, metalContext: metalContext)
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
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        if let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
            return thumb
        }
        if let full = CGImageSourceCreateImageAtIndex(source, 0, nil) {
            return full
        }
        throw RAWDecodeError.unreadableSource
    }

    private func renderAsync(ciImage: CIImage, maxDimension: Int?, metalContext: MetalContext) async throws -> SendableTexture {
        try Task.checkCancellation()

        var image = ciImage
        let origin = image.extent.origin
        if origin != .zero {
            image = image.transformed(by: CGAffineTransform(translationX: -origin.x, y: -origin.y))
        }

        if let maxDim = maxDimension, maxDim > 0 {
            let maxSide = max(image.extent.width, image.extent.height)
            if maxSide > CGFloat(maxDim) {
                let scale = CGFloat(maxDim) / maxSide
                image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            }
        }

        let width = max(1, Int(image.extent.width.rounded()))
        let height = max(1, Int(image.extent.height.rounded()))
        let shouldMipmap = width >= 4 && height >= 4

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float,
            width: width,
            height: height,
            mipmapped: shouldMipmap
        )
        desc.usage = [.shaderRead, .shaderWrite]
        desc.storageMode = .private

        // Check cancellation immediately before allocating potentially large (e.g., 119 MB) `.rgba16Float` textures.
        try Task.checkCancellation()
        guard let texture = metalContext.device.makeTexture(descriptor: desc) else {
            throw RAWDecodeError.textureAllocationFailed
        }

        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let box = SendableTexture(texture)
        let preparedImage = image

        try Task.checkCancellation()
        let cancelToken = RenderCancellationToken()
        if Task.isCancelled {
            cancelToken.cancel()
        }

        // Pass `commandBuffer: nil` per Apple's CIRenderDestination guidance so multi-pass RAW
        // pipelines recycle transient Metal heap allocations on `MetalContext.decodeCommandQueue`,
        // and wait on a dedicated GCD queue so Swift Concurrency cooperative threads are never blocked.
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                Self.renderQueue.async {
                    do {
                        try cancelToken.checkCancellation()
                        let destination = CIRenderDestination(
                            width: width,
                            height: height,
                            pixelFormat: .rgba16Float,
                            commandBuffer: nil,
                            mtlTextureProvider: { box.texture }
                        )
                        destination.colorSpace = metalContext.displayP3ColorSpace
                        destination.isFlipped = true

                        try cancelToken.checkCancellation()
                        let task = try metalContext.ciContext.startTask(
                            toRender: preparedImage,
                            from: bounds,
                            to: destination,
                            at: .zero
                        )
                        _ = try task.waitUntilCompleted()
                        continuation.resume()
                    } catch is CancellationError {
                        continuation.resume(throwing: CancellationError())
                    } catch {
                        continuation.resume(throwing: RAWDecodeError.gpuRenderFailed(error.localizedDescription))
                    }
                }
            }
        } onCancel: {
            cancelToken.cancel()
        }

        if shouldMipmap {
            try Task.checkCancellation()
            try await generateMipmapsAsync(for: box, metalContext: metalContext)
        }

        return box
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
