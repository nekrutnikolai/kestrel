import CoreGraphics
import CoreImage
import Dispatch
import Foundation
import ImageIO
import KestrelCore
import Metal

/// Errors raised during Tier 1 preview extraction or Tier 2 GPU RAW demosaicing.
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
    ///   `RAWDecodeError` if decoding fails.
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
    ///   `RAWDecodeError` if decoding fails.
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
    ///   `RAWDecodeError` if demosaicing or GPU rendering fails.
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
    ///   `RAWDecodeError` if demosaicing or GPU rendering fails.
    func decodeGPU(
        from data: Data,
        isRAW: Bool,
        identifierHint: String?,
        orientation: CGImagePropertyOrientation?,
        maxDimension: Int?,
        metalContext: MetalContext
    ) async throws -> SendableTexture
}

/// Native Apple Silicon Two-Tier RAW decoder:
/// - Tier 1: Instant embedded RAW JPEG previews via `CGImageSource`.
/// - Tier 2: Scale-aware 16-bit GPU RAW demosaic via `CIRAWFilter` into mipmapped Display P3 `MTLTexture`.
public struct AppleRAWDecoder: RAWDecoder {
    private static let renderQueue = DispatchQueue(
        label: "com.nekrutnikolai.kestrel.raw-render",
        qos: .userInitiated,
        attributes: .concurrent
    )

    /// Creates a native Apple Silicon RAW decoder.
    public init() {}

    /// Decodes a Tier 1 fast preview thumbnail from a local RAW or standard image URL.
    ///
    /// Args:
    ///   url: Local file URL to decode.
    ///   maxPixelSize: Longest edge in pixels for the returned preview.
    ///
    /// Returns:
    ///   An orientation-corrected `CGImage` preview.
    ///
    /// Throws:
    ///   `RAWDecodeError.unreadableSource` if ImageIO cannot decode the file.
    public func decodePreview(from url: URL, maxPixelSize: Int = 512) async throws -> CGImage {
        try Task.checkCancellation()
        return try await Task.detached(priority: .utility) {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
                throw RAWDecodeError.unreadableSource
            }
            return try Self.makeThumbnail(from: source, maxPixelSize: maxPixelSize)
        }.value
    }

    /// Decodes a Tier 1 fast preview thumbnail from raw file bytes in memory.
    ///
    /// Args:
    ///   data: Encoded RAW or standard image bytes.
    ///   maxPixelSize: Longest edge in pixels for the returned preview.
    ///
    /// Returns:
    ///   An orientation-corrected `CGImage` preview.
    ///
    /// Throws:
    ///   `RAWDecodeError.unreadableSource` if ImageIO cannot decode the payload.
    public func decodePreview(from data: Data, maxPixelSize: Int = 512) async throws -> CGImage {
        try Task.checkCancellation()
        return try await Task.detached(priority: .utility) {
            guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
                throw RAWDecodeError.unreadableSource
            }
            return try Self.makeThumbnail(from: source, maxPixelSize: maxPixelSize)
        }.value
    }

    /// Performs Tier 2 16-bit GPU RAW demosaic (or direct image decode) from a file URL into a mipmapped `MTLTexture`.
    ///
    /// Uses `CIRAWFilter.scaleFactor` when `maxDimension` is smaller than `nativeSize` to avoid
    /// 60–100 MP full-sensor intermediate allocations unless 1:1 pixel zoom is requested.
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
    ///   `RAWDecodeError` if reading, demosaicing, or Metal texture rendering fails.
    public func decodeGPU(from url: URL, maxDimension: Int? = nil, metalContext: MetalContext) async throws -> SendableTexture {
        try Task.checkCancellation()
        let isRAW = EXIFExtractor.isRAWURL(url)
        let ciImage: CIImage
        if isRAW, let rawFilter = CIRAWFilter(imageURL: url) {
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
        return try await renderAsync(ciImage: ciImage, maxDimension: maxDimension, metalContext: metalContext)
    }

    /// Performs Tier 2 16-bit GPU RAW demosaic from raw bytes into a mipmapped Display P3 `MTLTexture`.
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
    ///   `RAWDecodeError` if decoding or Metal texture rendering fails.
    public func decodeGPU(
        from data: Data,
        isRAW: Bool,
        identifierHint: String? = nil,
        orientation: CGImagePropertyOrientation? = nil,
        maxDimension: Int? = nil,
        metalContext: MetalContext
    ) async throws -> SendableTexture {
        try Task.checkCancellation()
        var ciImage: CIImage
        if isRAW, let rawFilter = CIRAWFilter(imageData: data, identifierHint: identifierHint) {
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
        return try await renderAsync(ciImage: ciImage, maxDimension: maxDimension, metalContext: metalContext)
    }

    /// Uploads an existing Tier 1 `CGImage` preview directly into a mipmapped Metal texture for instant display.
    ///
    /// Used when switching photos so the viewport immediately displays the newly selected frame's preview
    /// while Tier 2 16-bit RAW demosaicing runs in the background.
    ///
    /// Args:
    ///   cgImage: Preview `CGImage` to upload.
    ///   metalContext: Shared Apple Silicon Metal context.
    ///
    /// Returns:
    ///   A mipmapped Display P3 `SendableTexture`.
    ///
    /// Throws:
    ///   `RAWDecodeError` if GPU upload fails.
    public func upload(cgImage: CGImage, metalContext: MetalContext) async throws -> SendableTexture {
        let ciImage = CIImage(cgImage: cgImage)
        return try await renderAsync(ciImage: ciImage, maxDimension: nil, metalContext: metalContext)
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

        guard let texture = metalContext.device.makeTexture(descriptor: desc) else {
            throw RAWDecodeError.textureAllocationFailed
        }

        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let box = SendableTexture(texture)
        let preparedImage = image

        // Pass `commandBuffer: nil` per Apple's CIRenderDestination guidance so multi-pass RAW
        // pipelines recycle transient Metal heap allocations, and wait on a dedicated GCD queue
        // so Swift Concurrency cooperative threads are never blocked.
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            Self.renderQueue.async {
                do {
                    let destination = CIRenderDestination(
                        width: width,
                        height: height,
                        pixelFormat: .rgba16Float,
                        commandBuffer: nil,
                        mtlTextureProvider: { box.texture }
                    )
                    destination.colorSpace = metalContext.displayP3ColorSpace
                    destination.isFlipped = true

                    let task = try metalContext.ciContext.startTask(
                        toRender: preparedImage,
                        from: bounds,
                        to: destination,
                        at: .zero
                    )
                    _ = try task.waitUntilCompleted()
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: RAWDecodeError.gpuRenderFailed(error.localizedDescription))
                }
            }
        }

        if shouldMipmap {
            try await generateMipmapsAsync(for: box, metalContext: metalContext)
        }

        return box
    }

    private func generateMipmapsAsync(for box: SendableTexture, metalContext: MetalContext) async throws {
        guard let commandBuffer = metalContext.commandQueue.makeCommandBuffer(),
              let blit = commandBuffer.makeBlitCommandEncoder() else {
            throw RAWDecodeError.gpuRenderFailed("Unable to encode mipmap blit command")
        }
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
