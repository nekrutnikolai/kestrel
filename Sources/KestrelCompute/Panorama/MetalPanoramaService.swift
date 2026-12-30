import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import KestrelCore
import Metal

/// Apple Silicon Metal Panorama Stitching Engine (Phase 3), conforming to `PanoramaService`.
///
/// Orchestrates multi-frame panorama stitching end-to-end:
/// 1. Frame decoding via an injected `imageLoader` or native `AppleRAWDecoder` / `CIRAWFilter`.
/// 2. Pairwise `Vision` homography/translation registration refined with Shi-Tomasi/Harris corner
///    ZNCC patch matching + RANSAC and `Accelerate` global drift/bundle leveling.
/// 3. Automatic or explicit projection resolution (`.planar`, `.cylindrical`, `.spherical`) using
///    EXIF focal length + overlap FOV, with single-pass `horizonAngleDegrees` leveling.
/// 4. Per-channel `(R, G, B)` regularized least-squares linear exposure & white-balance gain equalization.
/// 5. Global minimum-energy dynamic-programming seam finding across overlap zones.
/// 6. Tiled Apple Silicon Metal compute warping & Burt–Adelson multi-band Laplacian pyramid blending
///    (with safe `> 16384` px tiled support and a clean `Accelerate`/CoreGraphics CPU fallback when
///    `MTLCreateSystemDefaultDevice() == nil` in headless CI).
/// 7. Optional `autoCrop` computing the exact largest inscribed interior rectangle free of warp borders.
public final class MetalPanoramaService: PanoramaService, @unchecked Sendable {
    /// Image loader signature accepting a `PhotoAsset` and optional longest-edge cap (`nil` = full sensor).
    public typealias ImageLoader = @Sendable (PhotoAsset, Int?) async throws -> CGImage

    private let metalContext: MetalContext?
    private let imageLoader: ImageLoader
    private let blenderLock = NSLock()
    private var cachedMetalBlender: MetalPanoramaTileBlender?
    private var attemptedMetalInit: Bool = false

    /// Whether a hardware Metal GPU is available for accelerated tiled panorama warping and blending.
    public var isHardwareAccelerated: Bool {
        metalContext != nil || MTLCreateSystemDefaultDevice() != nil
    }

    /// Creates a Metal panorama stitching service with an optional shared `MetalContext` and custom image loader.
    ///
    /// Args:
    ///   metalContext: Optional shared `MetalContext`. When `nil`, the service acquires the system
    ///     default `MTLDevice` lazily when available and falls back cleanly to CPU blending in headless CI.
    ///   imageLoader: Optional async image loader `(PhotoAsset, Int?) async throws -> CGImage`. Defaults
    ///     to decoding local files via `AppleRAWDecoder` (`CIRAWFilter` / `ImageIO`).
    public init(
        metalContext: MetalContext? = nil,
        imageLoader: ImageLoader? = nil
    ) {
        self.metalContext = metalContext
        self.imageLoader = imageLoader ?? Self.makeDefaultLoader(metalContext: metalContext)
    }

    /// Stitches a multi-frame panorama sweep into a Display P3 `CGImage` master.
    ///
    /// Honors Swift structured concurrency cancellation (`Task.checkCancellation()`) across every
    /// pipeline stage and reports monotonic progress via `onProgress`.
    ///
    /// Args:
    ///   request: `PanoramaRequest` specifying ordered assets, projection mode, horizon angle,
    ///     `autoCrop`, and optional `maxWorkingDimension`.
    ///   onProgress: Progress callback receiving `(stageName, fraction)` in `[0.0, 1.0]`.
    ///
    /// Returns:
    ///   A `PanoramaResult` containing the stitched Display P3 `CGImage`, resolved concrete projection,
    ///   final pixel dimensions, and elapsed wall-clock seconds.
    ///
    /// Throws:
    ///   `CancellationError` if cancelled, or `PanoramaError` if decoding, registration, or rendering fails.
    public func stitchPanorama(
        _ request: PanoramaRequest,
        onProgress: @Sendable (String, Double) -> Void
    ) async throws -> PanoramaResult {
        try Task.checkCancellation()
        let startTime = CFAbsoluteTimeGetCurrent()

        guard request.assets.count >= 2 else {
            throw PanoramaError.insufficientFrames
        }

        // Stage 1: Decode input frames (0.00 -> 0.22).
        onProgress("Decoding Frames", 0.02)
        var decodedImages: [CGImage] = []
        decodedImages.reserveCapacity(request.assets.count)

        for (index, asset) in request.assets.enumerated() {
            try Task.checkCancellation()
            let loaded: CGImage
            do {
                loaded = try await imageLoader(asset, request.maxWorkingDimension)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw PanoramaError.imageLoadFailed(assetID: asset.id, reason: error.localizedDescription)
            }
            decodedImages.append(loaded)
            let fraction = 0.02 + 0.20 * (Double(index + 1) / Double(request.assets.count))
            onProgress("Decoding Frames", fraction)
        }

        // Stage 2: Pairwise Vision + Corner/Patch RANSAC registration & global drift leveling (0.22 -> 0.44).
        try Task.checkCancellation()
        onProgress("Registering Overlap", 0.24)
        let registration = try PanoramaRegistrationEngine.registerFrames(decodedImages) { regFraction in
            onProgress("Registering Overlap", 0.24 + 0.20 * regFraction)
        }

        // Build downscaled linear RGB proxies once for projection polish, gain estimation, and seam finding.
        try Task.checkCancellation()
        let linearProxies: [PanoramaLinearImage] = try decodedImages.enumerated().map { idx, cg in
            try Task.checkCancellation()
            guard let proxy = PanoramaLinearImage.from(cgImage: cg, maxDimension: 512) else {
                throw PanoramaError.renderFailed("Unable to prepare linear proxy for frame \(idx).")
            }
            return proxy
        }

        // Stage 3: Projection selection & horizon leveling layout (0.44 -> 0.52).
        onProgress("Projecting & Leveling Horizon", 0.46)
        var layout = try PanoramaProjectionSolver.buildLayout(
            request: request,
            decodedImages: decodedImages,
            registration: registration,
            linearProxies: linearProxies
        )
        onProgress("Projecting & Leveling Horizon", 0.52)

        // Stage 4: Per-channel (R, G, B) exposure & white-balance linear gain compensation (0.52 -> 0.62).
        try Task.checkCancellation()
        onProgress("Equalizing Exposure & White Balance", 0.54)
        let gains = PanoramaGainCompensator.computeLinearGains(proxies: linearProxies, layout: layout)
        for i in 0..<layout.frames.count {
            layout.frames[i].linearGain = gains[i]
        }
        onProgress("Equalizing Exposure & White Balance", 0.62)

        // Stage 5: Minimum-energy dynamic-programming seam finding (0.62 -> 0.72).
        try Task.checkCancellation()
        onProgress("Finding Minimum-Energy Seams", 0.64)
        let seamMap = try PanoramaSeamFinder.computeSeamMap(
            proxies: linearProxies,
            layout: layout
        )
        onProgress("Finding Minimum-Energy Seams", 0.72)

        // Stage 6: Tiled Metal GPU warp & multi-band Laplacian pyramid blend (with CPU fallback) (0.72 -> 0.94).
        try Task.checkCancellation()
        let rendered: PanoramaRenderedOutput
        if let metalBlender = resolveMetalBlender() {
            onProgress("Metal Multi-Band Blending", 0.74)
            rendered = try await metalBlender.render(
                images: decodedImages,
                layout: layout,
                seamMap: seamMap
            ) { tileFraction in
                onProgress("Metal Multi-Band Blending", 0.74 + 0.20 * tileFraction)
            }
        } else {
            onProgress("Multi-Band Blending (CPU)", 0.74)
            rendered = try CPUPanoramaTileBlender.render(
                images: decodedImages,
                layout: layout,
                seamMap: seamMap
            ) { tileFraction in
                onProgress("Multi-Band Blending (CPU)", 0.74 + 0.20 * tileFraction)
            }
        }

        // Stage 7: Optionally auto-crop into a tight pixel buffer and build Display P3 CGImage (0.94 -> 1.00).
        try Task.checkCancellation()
        onProgress("Finalizing Panorama", 0.95)

        let finalImage: CGImage
        if request.autoCrop {
            onProgress("Auto-Cropping Warp Borders", 0.97)
            let cropRect = PanoramaAutoCropper.largestInscribedRectangle(
                coverageMask: rendered.coverageMask,
                width: rendered.width,
                height: rendered.height,
                safetyInset: 1
            )
            let cropX = max(0, min(rendered.width - 1, Int(cropRect.minX.rounded())))
            let cropY = max(0, min(rendered.height - 1, Int(cropRect.minY.rounded())))
            let cropW = max(1, min(rendered.width - cropX, Int(cropRect.width.rounded())))
            let cropH = max(1, min(rendered.height - cropY, Int(cropRect.height.rounded())))

            if cropX > 0 || cropY > 0 || cropW < rendered.width || cropH < rendered.height {
                let tightBuffer = Self.extractCroppedRGBA8(
                    from: rendered.rgba8,
                    sourceWidth: rendered.width,
                    x: cropX,
                    y: cropY,
                    width: cropW,
                    height: cropH
                )
                finalImage = try makeDisplayP3CGImage(
                    rgba8: tightBuffer,
                    width: cropW,
                    height: cropH
                )
            } else {
                finalImage = try makeDisplayP3CGImage(
                    rgba8: rendered.rgba8,
                    width: rendered.width,
                    height: rendered.height
                )
            }
        } else {
            finalImage = try makeDisplayP3CGImage(
                rgba8: rendered.rgba8,
                width: rendered.width,
                height: rendered.height
            )
        }

        let elapsed = CFAbsoluteTimeGetCurrent() - startTime
        onProgress("Completed", 1.0)

        return PanoramaResult(
            groupID: request.groupID,
            stitchedImage: finalImage,
            resolvedProjection: layout.resolvedProjection,
            pixelWidth: finalImage.width,
            pixelHeight: finalImage.height,
            elapsedSeconds: elapsed
        )
    }

    // MARK: - Private Helpers

    private func resolveMetalBlender() -> MetalPanoramaTileBlender? {
        blenderLock.withLock {
            if attemptedMetalInit {
                return cachedMetalBlender
            }
            attemptedMetalInit = true
            let device: MTLDevice?
            let queue: MTLCommandQueue?
            if let ctx = metalContext {
                device = ctx.device
                queue = ctx.decodeCommandQueue
            } else {
                let sysDevice = MTLCreateSystemDefaultDevice()
                device = sysDevice
                queue = sysDevice?.makeCommandQueue()
            }
            guard let dev = device, let q = queue else {
                return nil
            }
            cachedMetalBlender = try? MetalPanoramaTileBlender(device: dev, commandQueue: q)
            return cachedMetalBlender
        }
    }

    private func makeDisplayP3CGImage(rgba8: [UInt8], width: Int, height: Int) throws -> CGImage {
        let colorSpace = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        let data = Data(rgba8)
        guard let provider = CGDataProvider(data: data as CFData) else {
            throw PanoramaError.renderFailed("Unable to create CGDataProvider for stitched panorama.")
        }
        let bitmapInfo = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        )
        guard let image = CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        ) else {
            throw PanoramaError.renderFailed("Unable to construct Display P3 CGImage (\(width) × \(height)).")
        }
        return image
    }

    /// Copies a cropped sub-rectangle of row-major RGBA8 pixels into a tightly packed `[UInt8]` buffer
    /// so the resulting `CGImage` does not retain the full uncropped panorama `CGDataProvider`.
    private static func extractCroppedRGBA8(
        from source: [UInt8],
        sourceWidth: Int,
        x: Int,
        y: Int,
        width: Int,
        height: Int
    ) -> [UInt8] {
        let rowByteCount = width * 4
        var cropped = [UInt8](repeating: 0, count: height * rowByteCount)
        source.withUnsafeBytes { srcRaw in
            cropped.withUnsafeMutableBytes { dstRaw in
                guard let srcBase = srcRaw.baseAddress, let dstBase = dstRaw.baseAddress else { return }
                let srcStride = sourceWidth * 4
                let xByteOffset = x * 4
                for row in 0..<height {
                    let srcPtr = srcBase.advanced(by: (y + row) * srcStride + xByteOffset)
                    let dstPtr = dstBase.advanced(by: row * rowByteCount)
                    memcpy(dstPtr, srcPtr, rowByteCount)
                }
            }
        }
        return cropped
    }

    /// Default local-file frame loader using `AppleRAWDecoder` (with `CIRAWFilter` / `ImageIO`).
    private static func makeDefaultLoader(metalContext: MetalContext?) -> ImageLoader {
        let rawDecoder = AppleRAWDecoder()
        let ciContext = metalContext?.ciContext ?? CIContext(options: [
            .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
                ?? CGColorSpaceCreateDeviceRGB(),
            .outputColorSpace: CGColorSpace(name: CGColorSpace.displayP3)
                ?? CGColorSpaceCreateDeviceRGB()
        ])
        let displayP3 = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()

        return { asset, maxDimension in
            try Task.checkCancellation()
            guard let url = asset.fileURL else {
                throw PanoramaError.imageLoadFailed(
                    assetID: asset.id,
                    reason: "No local file URL available; inject a custom imageLoader for Apple Photos assets."
                )
            }

            // If a working cap is specified and smaller than embedded previews, fast-decode via AppleRAWDecoder/CIRAWFilter.
            let isRAW = asset.metadata.isRAW || EXIFExtractor.isRAWURL(url)
            if isRAW {
                return try await Task.detached(priority: .userInitiated) {
                    try Task.checkCancellation()
                    if let rawFilter = CIRAWFilter(imageURL: url) {
                        rawFilter.isDraftModeEnabled = false
                        if let maxDim = maxDimension, maxDim > 0 {
                            let native = rawFilter.nativeSize
                            let maxSide = max(native.width, native.height)
                            if maxSide > CGFloat(maxDim) {
                                rawFilter.scaleFactor = max(0.125, min(1.0, Float(CGFloat(maxDim) / maxSide)))
                            }
                        }
                        if var ciImage = rawFilter.outputImage {
                            let origin = ciImage.extent.origin
                            if origin != .zero {
                                ciImage = ciImage.transformed(by: CGAffineTransform(translationX: -origin.x, y: -origin.y))
                            }
                            if let maxDim = maxDimension, maxDim > 0 {
                                let maxSide = max(ciImage.extent.width, ciImage.extent.height)
                                if maxSide > CGFloat(maxDim) {
                                    let scale = CGFloat(maxDim) / maxSide
                                    ciImage = ciImage.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                                }
                            }
                            if let cg = ciContext.createCGImage(ciImage, from: ciImage.extent, format: .RGBA8, colorSpace: displayP3) {
                                return cg
                            }
                        }
                    }
                    // Fallback to AppleRAWDecoder preview extraction if CIRAWFilter is unavailable for this format.
                    return try await rawDecoder.decodePreview(from: url, maxPixelSize: maxDimension ?? 4096)
                }.value
            }

            // Standard image formats (JPEG, HEIF, PNG, TIFF): orientation-corrected ImageIO decode.
            if let maxDim = maxDimension, maxDim > 0 {
                return try await rawDecoder.decodePreview(from: url, maxPixelSize: maxDim)
            }
            return try await Task.detached(priority: .userInitiated) {
                try Task.checkCancellation()
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
                    throw RAWDecodeError.unreadableSource
                }
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceShouldCacheImmediately: true
                ]
                if let oriented = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
                    return oriented
                }
                if let full = CGImageSourceCreateImageAtIndex(source, 0, nil) {
                    return full
                }
                throw RAWDecodeError.unreadableSource
            }.value
        }
    }
}
