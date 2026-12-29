import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import KestrelCore
import Metal

public enum RAWDecodeError: Error, LocalizedError {
    case unreadableSource
    case demosaicFailed
    case textureAllocationFailed

    public var errorDescription: String? {
        switch self {
        case .unreadableSource: return "Unable to read image or RAW file."
        case .demosaicFailed: return "GPU RAW demosaic failed."
        case .textureAllocationFailed: return "Failed to allocate Metal texture."
        }
    }
}

/// Pluggable RAW decoder interface (ADR-002): native `CIRAWFilter` by default,
/// with an extension seam for `LibRaw` if future camera formats require it.
public protocol RAWDecoder: Sendable {
    func decodePreview(from url: URL, maxPixelSize: Int) async throws -> CGImage
    func decodePreview(from data: Data, maxPixelSize: Int) async throws -> CGImage
    func decodeGPU(from url: URL, maxDimension: Int?, metalContext: MetalContext) async throws -> SendableTexture
    func decodeGPU(from data: Data, isRAW: Bool, maxDimension: Int?, metalContext: MetalContext) async throws -> SendableTexture
}

/// Native Apple Silicon Two-Tier RAW decoder:
/// - Tier 1: Instant embedded RAW JPEG previews via `CGImageSource`.
/// - Tier 2: 16-bit GPU-accelerated RAW demosaic via `CIRAWFilter` into Display P3 `MTLTexture`.
public struct AppleRAWDecoder: RAWDecoder {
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
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            throw RAWDecodeError.unreadableSource
        }
        return try makeThumbnail(from: source, maxPixelSize: maxPixelSize)
    }

    /// Decodes a Tier 1 fast preview thumbnail from raw file bytes in memory.
    ///
    /// Args:
    ///   data: Encoded RAW or standard image bytes (e.g., from `PhotoKit`).
    ///   maxPixelSize: Longest edge in pixels for the returned preview.
    ///
    /// Returns:
    ///   An orientation-corrected `CGImage` preview.
    ///
    /// Throws:
    ///   `RAWDecodeError.unreadableSource` if ImageIO cannot decode the payload.
    public func decodePreview(from data: Data, maxPixelSize: Int = 512) async throws -> CGImage {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            throw RAWDecodeError.unreadableSource
        }
        return try makeThumbnail(from: source, maxPixelSize: maxPixelSize)
    }

    /// Performs Tier 2 16-bit GPU RAW demosaic (or direct image decode) into an `MTLTexture`.
    ///
    /// Args:
    ///   url: Local file URL of the RAW or standard image.
    ///   maxDimension: Optional longest-edge cap in pixels to stay within GPU working set.
    ///   metalContext: Shared Apple Silicon Metal and Display P3 CoreImage context.
    ///
    /// Returns:
    ///   A Display P3 `.rgba16Float` `MTLTexture` ready for 120Hz viewport presentation.
    ///
    /// Throws:
    ///   `RAWDecodeError` if reading, demosaicing, or Metal texture allocation fails.
    public func decodeGPU(from url: URL, maxDimension: Int? = nil, metalContext: MetalContext) async throws -> SendableTexture {
        let isRAW = EXIFExtractor.isRAWURL(url)
        let ciImage: CIImage
        if isRAW, let rawFilter = CIRAWFilter(imageURL: url) {
            rawFilter.isDraftModeEnabled = false
            rawFilter.scaleFactor = 1.0
            guard let output = rawFilter.outputImage else {
                throw RAWDecodeError.demosaicFailed
            }
            ciImage = output
        } else if let direct = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]) {
            ciImage = direct
        } else {
            throw RAWDecodeError.unreadableSource
        }
        return try render(ciImage: ciImage, maxDimension: maxDimension, metalContext: metalContext)
    }

    /// Performs Tier 2 16-bit GPU RAW demosaic from raw bytes into a Display P3 `MTLTexture`.
    ///
    /// Args:
    ///   data: Original RAW or standard image bytes (e.g., fetched via `PhotoKit`).
    ///   isRAW: Whether to prefer `CIRAWFilter` GPU demosaicing.
    ///   maxDimension: Optional longest-edge cap in pixels.
    ///   metalContext: Shared Apple Silicon Metal and Display P3 CoreImage context.
    ///
    /// Returns:
    ///   A Display P3 `.rgba16Float` `MTLTexture`.
    ///
    /// Throws:
    ///   `RAWDecodeError` if decoding or Metal texture allocation fails.
    public func decodeGPU(from data: Data, isRAW: Bool, maxDimension: Int? = nil, metalContext: MetalContext) async throws -> SendableTexture {
        let ciImage: CIImage
        if isRAW, let rawFilter = CIRAWFilter(imageData: data, identifierHint: nil) {
            rawFilter.isDraftModeEnabled = false
            rawFilter.scaleFactor = 1.0
            guard let output = rawFilter.outputImage else {
                throw RAWDecodeError.demosaicFailed
            }
            ciImage = output
        } else if let direct = CIImage(data: data, options: [.applyOrientationProperty: true]) {
            ciImage = direct
        } else {
            throw RAWDecodeError.unreadableSource
        }
        return try render(ciImage: ciImage, maxDimension: maxDimension, metalContext: metalContext)
    }

    public func upload(cgImage: CGImage, metalContext: MetalContext) throws -> SendableTexture {
        let ciImage = CIImage(cgImage: cgImage)
        return try render(ciImage: ciImage, maxDimension: nil, metalContext: metalContext)
    }

    private func makeThumbnail(from source: CGImageSource, maxPixelSize: Int) throws -> CGImage {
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

    private func render(ciImage: CIImage, maxDimension: Int?, metalContext: MetalContext) throws -> SendableTexture {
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

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.usage = [.shaderRead, .shaderWrite]
        desc.storageMode = .private

        guard let texture = metalContext.device.makeTexture(descriptor: desc),
              let commandBuffer = metalContext.commandQueue.makeCommandBuffer() else {
            throw RAWDecodeError.textureAllocationFailed
        }

        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let destination = CIRenderDestination(
            width: width,
            height: height,
            pixelFormat: .rgba16Float,
            commandBuffer: commandBuffer,
            mtlTextureProvider: { texture }
        )
        destination.colorSpace = metalContext.displayP3ColorSpace
        destination.isFlipped = true

        try metalContext.ciContext.startTask(toRender: image, from: bounds, to: destination, at: .zero)
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()

        return SendableTexture(texture)
    }
}
