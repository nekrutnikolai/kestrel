import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import KestrelCore
import Metal

/// Apple Silicon Metal Panorama Pro Stitching Engine, conforming to `PanoramaService`.
///
/// Orchestrates multi-frame 16-bit panorama stitching end-to-end:
/// 1. 16-bit Extended Linear RAW decoding via an injected `imageLoader` or native `CIRAWFilter`
///    with built-in lens correction, `autoreleasepool` memory hygiene, and `CIContext.clearCaches()`.
/// 2. Pairwise `Vision` homography/translation registration refined with Harris corner ZNCC patch
///    matching + RANSAC, quality gating, cross-row loop closure, and MST global drift leveling.
/// 3. Portrait & crop-factor-aware 35mm focal-length estimation, true 3D spherical rotation bundle
///    adjustment (`R_i ∈ SO(3), f`), and Brown & Lowe (2007) §5 horizon wave straightening.
/// 4. Joint smooth radial lens vignetting `V(r) = 1 + c1 r^2 + c2 r^4` + per-frame `(R, G, B)`
///    exposure & white-balance linear gain compensation.
/// 5. Optimal non-monotonic 2D Dinic min-cut / max-flow Graph-Cut seam finding across overlaps.
/// 6. 16-bit tiled Apple Silicon Metal compute warping (anti-ringing Catmull-Rom bicubic), smooth
///    bilinear seam-weight upsampling, and 6-level Burt–Adelson 5×5 multi-band Laplacian pyramid
///    blending (with a 16-bit CPU fallback when `MTLCreateSystemDefaultDevice() == nil`).
/// 7. Optional content-preserving `boundaryWarp`, exact largest inscribed `autoCrop`, 16-bit
///    Display P3 `CGImage` output, and diagnostic **Alignment & Matched-Features Viewer** map.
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
    ///     to decoding local files via `CIRAWFilter` (16-bit Display P3 with lens correction) / `ImageIO`.
    public init(
        metalContext: MetalContext? = nil,
        imageLoader: ImageLoader? = nil
    ) {
        self.metalContext = metalContext
        self.imageLoader = imageLoader ?? Self.makeDefaultLoader(metalContext: metalContext)
    }

    /// Stitches a multi-frame panorama sweep into a 16-bit Display P3 `CGImage` master and generates
    /// the diagnostic **Alignment & Matched-Features** map.
    ///
    /// Honors Swift structured concurrency cancellation (`Task.checkCancellation()`) across every
    /// pipeline stage and reports monotonic progress via `onProgress`.
    ///
    /// Args:
    ///   request: `PanoramaRequest` specifying ordered assets, projection mode, horizon angle,
    ///     `boundaryWarp`, `autoCrop`, and optional `maxWorkingDimension`.
    ///   onProgress: Progress callback receiving `(stageName, fraction)` in `[0.0, 1.0]`.
    ///
    /// Returns:
    ///   A `PanoramaResult` containing the 16-bit Display P3 stitched `CGImage`, diagnostic
    ///   `alignmentMapImage`, `matchedFeatureCount`, resolved concrete projection, pixel dimensions,
    ///   and elapsed wall-clock seconds.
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

        // Stage 1: Decode 16-bit input frames with autoreleasepool hygiene (0.00 -> 0.22).
        // Scale per-frame working decode cap smoothly on wide 7+ frame sweeps when no explicit cap was set,
        // cutting 12+ frame RAW decode peak Unified Memory by ~44% while still producing ~20,000+ px masters.
        let perFrameMaxDimension: Int? = {
            if let explicit = request.maxWorkingDimension {
                return explicit
            }
            switch request.assets.count {
            case 0...6:
                return nil
            case 7...10:
                return 3584
            case 11...16:
                return 3072
            default:
                return 2560
            }
        }()

        onProgress("Decoding Frames", 0.02)
        var decodedImages: [CGImage] = []
        decodedImages.reserveCapacity(request.assets.count)

        for (index, asset) in request.assets.enumerated() {
            try Task.checkCancellation()
            let loaded: CGImage
            do {
                loaded = try await imageLoader(asset, perFrameMaxDimension)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw PanoramaError.imageLoadFailed(assetID: asset.id, reason: error.localizedDescription)
            }
            decodedImages.append(loaded)
            let fraction = 0.02 + 0.20 * (Double(index + 1) / Double(request.assets.count))
            onProgress("Decoding Frames", fraction)
        }
        metalContext?.recycleCIContext()

        // Stage 2: Pairwise Vision + Harris/ZNCC RANSAC registration, quality gate & MST leveling (0.22 -> 0.42).
        try Task.checkCancellation()
        onProgress("Registering Overlap", 0.24)
        let registration = try PanoramaRegistrationEngine.registerFrames(decodedImages) { regFraction in
            onProgress("Registering Overlap", 0.24 + 0.18 * regFraction)
        }

        // Build downscaled 16-bit-decoded linear RGB proxies once for vignette/gain estimation and seam finding.
        try Task.checkCancellation()
        var linearProxies: [PanoramaLinearImage] = try decodedImages.enumerated().map { idx, cg in
            try Task.checkCancellation()
            guard let proxy = PanoramaLinearImage.from(cgImage: cg, maxDimension: 512) else {
                throw PanoramaError.renderFailed("Unable to prepare linear proxy for frame \(idx).")
            }
            return proxy
        }

        // Stage 3: 3D Spherical Rotation Bundle Adjustment + Horizon Wave Straightening (0.42 -> 0.52).
        onProgress("3D Bundle & Horizon Straightening", 0.44)
        var layout = try PanoramaProjectionSolver.buildLayout(
            request: request,
            decodedImages: decodedImages,
            registration: registration,
            linearProxies: linearProxies
        )
        onProgress("3D Bundle & Horizon Straightening", 0.52)

        // Stage 4: Joint radial lens vignetting + per-frame (R, G, B) linear gain compensation (0.52 -> 0.62).
        try Task.checkCancellation()
        onProgress("Equalizing Exposure & Vignetting", 0.54)
        let photometric = PanoramaGainCompensator.computeJointGainsAndVignette(
            proxies: linearProxies,
            layout: layout
        )
        layout.vignette = photometric.vignette
        for i in 0..<layout.frames.count {
            layout.frames[i].linearGain = photometric.frameGains[i]
        }
        onProgress("Equalizing Exposure & Vignetting", 0.62)

        // Stage 5: Optimal 2D Graph-Cut seam finding (0.62 -> 0.72).
        try Task.checkCancellation()
        onProgress("Finding Optimal Graph-Cut Seams", 0.64)
        let seamMap = try PanoramaSeamFinder.computeSeamMap(
            proxies: linearProxies,
            layout: layout
        )
        linearProxies.removeAll(keepingCapacity: false)
        onProgress("Finding Optimal Graph-Cut Seams", 0.72)

        // Stage 6: 16-bit Tiled Metal GPU Catmull-Rom warp & 6-level multi-band blend (0.72 -> 0.92).
        try Task.checkCancellation()
        var renderedOpt: PanoramaRenderedOutput?
        if let metalBlender = resolveMetalBlender() {
            onProgress("Metal 16-Bit Multi-Band Blending", 0.74)
            renderedOpt = try await metalBlender.render(
                images: decodedImages,
                layout: layout,
                seamMap: seamMap
            ) { tileFraction in
                onProgress("Metal 16-Bit Multi-Band Blending", 0.74 + 0.18 * tileFraction)
            }
        } else {
            onProgress("16-Bit Multi-Band Blending (CPU)", 0.74)
            renderedOpt = try CPUPanoramaTileBlender.render(
                images: decodedImages,
                layout: layout,
                seamMap: seamMap
            ) { tileFraction in
                onProgress("16-Bit Multi-Band Blending (CPU)", 0.74 + 0.18 * tileFraction)
            }
        }
        // Release full-resolution 16-bit source bitmaps immediately (~895 MB freed before Stage 7).
        decodedImages.removeAll(keepingCapacity: false)

        // Stage 7: Adaptive/Explicit Boundary Warp, Height-Preserving Auto-Crop, 16-bit Display P3 CGImage & Alignment Viewer (0.92 -> 1.00).
        try Task.checkCancellation()
        var effectiveBoundaryWarp = min(1.0, max(0.0, request.boundaryWarp))
        if request.autoCrop, let unwarped = renderedOpt {
            let preWarpSpans = PanoramaAutoCropper.medianValidSpans(
                coverageMask: unwarped.coverageMask,
                width: unwarped.width,
                height: unwarped.height
            )
            if preWarpSpans.medianColumnHeight >= 16.0 {
                let rawRect = PanoramaAutoCropper.largestInscribedRectangle(
                    coverageMask: unwarped.coverageMask,
                    width: unwarped.width,
                    height: unwarped.height,
                    safetyInset: 1
                )
                let heightRatio = Double(rawRect.height) / preWarpSpans.medianColumnHeight
                // When handheld vertical pitch drift or ridge-following sweep elevation shift would force
                // axis-aligned Auto-Crop to discard >15% of single-frame height, engage proportional
                // aspect-preserving Boundary Warp automatically so sky and foreground are never decapitated.
                if heightRatio < 0.85 {
                    let deficit = max(0.01, 1.0 - heightRatio)
                    let adaptiveWarp = min(0.88, max(0.0, 1.0 - (0.11 / deficit)))
                    effectiveBoundaryWarp = max(effectiveBoundaryWarp, adaptiveWarp)
                }
            }
        }

        var boundaryWarpField: PanoramaBoundaryWarpField?
        if effectiveBoundaryWarp > 0.005, let unwarped = renderedOpt {
            renderedOpt = nil
            onProgress("Applying Boundary Warp", 0.93)
            let warped = PanoramaBoundaryWarper.apply(
                to: unwarped,
                amount: effectiveBoundaryWarp,
                willAutoCrop: request.autoCrop
            )
            renderedOpt = warped.output
            boundaryWarpField = warped.field
        }

        try Task.checkCancellation()
        onProgress("Finalizing 16-Bit Panorama", 0.95)

        var cropOrigin = CGPoint.zero
        var finalPixels: [UInt16]
        let finalWidth: Int
        let finalHeight: Int

        do {
            guard let rendered = renderedOpt else {
                throw PanoramaError.renderFailed("Missing rendered panorama buffer.")
            }
            let canvasWidth = rendered.width
            let canvasHeight = rendered.height

            let postSpans = PanoramaAutoCropper.medianValidSpans(
                coverageMask: rendered.coverageMask,
                width: canvasWidth,
                height: canvasHeight
            )

            let targetCropRect: CGRect? = {
                if request.autoCrop {
                    onProgress("Auto-Cropping Warp Borders", 0.96)
                    let minCropHeight = max(8, Int((postSpans.medianColumnHeight * 0.65).rounded()))
                    return PanoramaAutoCropper.largestInscribedRectangle(
                        coverageMask: rendered.coverageMask,
                        width: canvasWidth,
                        height: canvasHeight,
                        safetyInset: 1,
                        minimumHeight: minCropHeight
                    )
                } else if effectiveBoundaryWarp > 0.005 {
                    // Trim empty all-zero outer margin rows/columns outside the aspect-preserving warp target band.
                    return postSpans.tightBounds
                }
                return nil
            }()

            if let cropRect = targetCropRect {
                let cropX = max(0, min(canvasWidth - 1, Int(cropRect.minX.rounded())))
                let cropY = max(0, min(canvasHeight - 1, Int(cropRect.minY.rounded())))
                let cropW = max(1, min(canvasWidth - cropX, Int(cropRect.width.rounded())))
                let cropH = max(1, min(canvasHeight - cropY, Int(cropRect.height.rounded())))

                if cropX > 0 || cropY > 0 || cropW < canvasWidth || cropH < canvasHeight {
                    cropOrigin = CGPoint(x: cropX, y: cropY)
                    let tightBuffer = Self.extractCroppedRGBA16(
                        from: rendered.rgba16,
                        sourceWidth: canvasWidth,
                        x: cropX,
                        y: cropY,
                        width: cropW,
                        height: cropH
                    )
                    // Drop uncropped 16-bit canvas & coverage mask (~860+ MB) before CGImage & Alignment allocation.
                    renderedOpt = nil
                    finalPixels = tightBuffer
                    finalWidth = cropW
                    finalHeight = cropH
                } else {
                    finalPixels = rendered.rgba16
                    finalWidth = canvasWidth
                    finalHeight = canvasHeight
                    renderedOpt = nil
                }
            } else {
                finalPixels = rendered.rgba16
                finalWidth = canvasWidth
                finalHeight = canvasHeight
                renderedOpt = nil
            }
        }

        let finalImage = try makeDisplayP3CGImage16(
            rgba16: finalPixels,
            width: finalWidth,
            height: finalHeight
        )
        finalPixels.removeAll(keepingCapacity: false)

        // Render diagnostic Alignment & Matched-Features Viewer overlay matching final warp & crop.
        try Task.checkCancellation()
        onProgress("Rendering Alignment Map", 0.98)
        let alignmentOverlay = PanoramaAlignmentMapRenderer.render(
            stitchedImage: finalImage,
            layout: layout,
            seamMap: seamMap,
            registration: registration,
            boundaryWarpField: boundaryWarpField,
            cropOrigin: cropOrigin
        )

        let elapsed = CFAbsoluteTimeGetCurrent() - startTime
        onProgress("Completed", 1.0)

        return PanoramaResult(
            groupID: request.groupID,
            stitchedImage: finalImage,
            resolvedProjection: layout.resolvedProjection,
            pixelWidth: finalImage.width,
            pixelHeight: finalImage.height,
            elapsedSeconds: elapsed,
            alignmentMapImage: alignmentOverlay.image,
            matchedFeatureCount: alignmentOverlay.matchedFeatureCount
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

    /// Wraps a tightly packed 16-bit Display P3 RGBA pixel array into an immutable `CGImage`.
    private func makeDisplayP3CGImage16(rgba16: [UInt16], width: Int, height: Int) throws -> CGImage {
        try autoreleasepool {
            let colorSpace = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
            let data = rgba16.withUnsafeBytes { Data($0) }
            guard let provider = CGDataProvider(data: data as CFData) else {
                throw PanoramaError.renderFailed("Unable to create 16-bit CGDataProvider for stitched panorama.")
            }
            let bitmapInfo = CGBitmapInfo(
                rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue
            )
            guard let image = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 16,
                bitsPerPixel: 64,
                bytesPerRow: width * 8,
                space: colorSpace,
                bitmapInfo: bitmapInfo,
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
            ) else {
                throw PanoramaError.renderFailed("Unable to construct 16-bit Display P3 CGImage (\(width) × \(height)).")
            }
            return image
        }
    }

    /// Copies a cropped sub-rectangle of row-major 16-bit RGBA pixels into a tightly packed `[UInt16]` buffer
    /// so the resulting `CGImage` does not retain the full uncropped panorama `CGDataProvider`.
    private static func extractCroppedRGBA16(
        from source: [UInt16],
        sourceWidth: Int,
        x: Int,
        y: Int,
        width: Int,
        height: Int
    ) -> [UInt16] {
        let rowElementCount = width * 4
        let rowByteCount = rowElementCount * MemoryLayout<UInt16>.stride
        var cropped = [UInt16](repeating: 0, count: height * rowElementCount)
        source.withUnsafeBytes { srcRaw in
            cropped.withUnsafeMutableBytes { dstRaw in
                guard let srcBase = srcRaw.baseAddress, let dstBase = dstRaw.baseAddress else { return }
                let srcStrideBytes = sourceWidth * 4 * MemoryLayout<UInt16>.stride
                let xByteOffset = x * 4 * MemoryLayout<UInt16>.stride
                for row in 0..<height {
                    let srcPtr = srcBase.advanced(by: (y + row) * srcStrideBytes + xByteOffset)
                    let dstPtr = dstBase.advanced(by: row * rowByteCount)
                    memcpy(dstPtr, srcPtr, rowByteCount)
                }
            }
        }
        return cropped
    }

    /// Default local-file frame loader using 16-bit extended-linear `CIRAWFilter` with built-in lens
    /// correction, `autoreleasepool` memory hygiene, and `CIContext.clearCaches()` between frames.
    private static func makeDefaultLoader(metalContext: MetalContext?) -> ImageLoader {
        let rawDecoder = AppleRAWDecoder()
        let ciContext = metalContext?.ciContext ?? CIContext(options: [
            .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
                ?? CGColorSpaceCreateDeviceRGB(),
            .outputColorSpace: CGColorSpace(name: CGColorSpace.displayP3)
                ?? CGColorSpaceCreateDeviceRGB(),
            .workingFormat: CIFormat.RGBAh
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

            let isRAW = asset.metadata.isRAW || EXIFExtractor.isRAWURL(url)
            if isRAW {
                return try await Task.detached(priority: .userInitiated) {
                    try Task.checkCancellation()
                    let decoded16Bit: CGImage? = autoreleasepool {
                        defer { ciContext.clearCaches() }
                        guard let rawFilter = CIRAWFilter(imageURL: url) else {
                            return nil
                        }
                        rawFilter.isDraftModeEnabled = false
                        if rawFilter.isLensCorrectionSupported {
                            rawFilter.isLensCorrectionEnabled = true
                        }
                        if let maxDim = maxDimension, maxDim > 0 {
                            let native = rawFilter.nativeSize
                            let maxSide = max(native.width, native.height)
                            if maxSide > CGFloat(maxDim) {
                                rawFilter.scaleFactor = max(0.125, min(1.0, Float(CGFloat(maxDim) / maxSide)))
                            }
                        }
                        guard var ciImage = rawFilter.outputImage else {
                            return nil
                        }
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
                        return ciContext.createCGImage(
                            ciImage,
                            from: ciImage.extent,
                            format: .RGBA16,
                            colorSpace: displayP3
                        )
                    }
                    if let cg = decoded16Bit {
                        return cg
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
                return try autoreleasepool {
                    let uncachedSourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
                    guard let source = CGImageSourceCreateWithURL(url as CFURL, uncachedSourceOptions) else {
                        throw RAWDecodeError.unreadableSource
                    }
                    let options: [CFString: Any] = [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceShouldCache: false,
                        kCGImageSourceShouldCacheImmediately: true
                    ]
                    if let oriented = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
                        return oriented
                    }
                    if let full = CGImageSourceCreateImageAtIndex(source, 0, uncachedSourceOptions) {
                        return full
                    }
                    throw RAWDecodeError.unreadableSource
                }
            }.value
        }
    }
}
