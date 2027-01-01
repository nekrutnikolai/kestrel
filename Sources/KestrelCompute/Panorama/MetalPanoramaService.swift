import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import KestrelCore
import Metal

/// Apple Silicon Metal Panorama Pro Stitching Engine, conforming to `PanoramaService`.
///
/// Orchestrates two-pass, column-streaming full-sensor 16-bit panorama stitching end-to-end:
/// 1. Pass 1 fast `1024 px` alignment proxy decoding via an injected `imageLoader` or native
///    `CIRAWFilter` with built-in lens correction, `autoreleasepool` memory hygiene, and
///    `CIContext.clearCaches()`.
/// 2. Pairwise `Vision` homography/translation registration refined with Harris corner ZNCC patch
///    matching + RANSAC, quality gating, cross-row loop closure, and MST global drift leveling.
/// 3. Portrait & crop-factor-aware 35mm focal-length estimation, true 3D spherical rotation bundle
///    adjustment (`R_i ∈ SO(3), f`), Brown & Lowe (2007) §5 horizon wave straightening, and
///    deterministic full-sensor layout upscaling up to `65,536 px` wide / `220 MP`.
/// 4. Joint smooth radial lens vignetting `V(r) = 1 + c1 r^2 + c2 r^4` + per-frame `(R, G, B)`
///    exposure & white-balance linear gain compensation.
/// 5. Optimal non-monotonic 2D Dinic min-cut / max-flow Graph-Cut seam finding across overlaps.
/// 6. Pass 2 column-major streaming 16-bit tiled Apple Silicon Metal compute warping (anti-ringing
///    Catmull-Rom bicubic), smooth bilinear seam-weight upsampling, and 6-level Burt–Adelson 5×5
///    multi-band Laplacian pyramid blending (with async 16-bit CPU fallback).
/// 7. Fused mask-first `boundaryWarp` + height-preserving exact largest inscribed `autoCrop` into
///    a single cropped 16-bit Display P3 `CGImage` master, CoreAnimation-safe `<= 8,192 px` 8-bit
///    Display P3 `displayPreviewImage` following Apple Human Interface Guidelines
///    (`https://developer.apple.com/design/human-interface-guidelines`), and diagnostic
///    **Alignment & Matched-Features Viewer** map.
public final class MetalPanoramaService: PanoramaService, @unchecked Sendable {
    /// Image loader signature accepting a `PhotoAsset` and optional longest-edge cap (`nil` = full sensor).
    public typealias ImageLoader = @Sendable (PhotoAsset, Int?) async throws -> CGImage

    /// Maximum pixel dimension (width or height) for CoreAnimation-safe 8-bit Display P3 panorama
    /// display previews (`8,192 px`).
    ///
    /// macOS `WindowServer` / `CALayer` can reject single layer textures wider than `8,192 px`
    /// (rendering an opaque black quad on ultra-wide panoramas). Capping `displayPreviewImage` at
    /// `8,192 px` in 8-bit Display P3 guarantees crisp viewport display while `stitchedImage`
    /// retains every native 16-bit sensor pixel, following Apple Human Interface Guidelines
    /// (`https://developer.apple.com/design/human-interface-guidelines`).
    public static let maxDisplayPreviewDimension: Int = 8_192

    /// Minimum longest-edge panorama dimension (`4,096 px`) triggering generation of a disk-backed
    /// deep-zoom JPEG tile pyramid for true `1:1` 120 Hz Metal viewport inspection.
    public static let minTiledPyramidDimension: Int = 4_096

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

        // Stage 1 (Pass 1): Decode lightweight alignment proxies (0.00 -> 0.22).
        // When `maxWorkingDimension <= 1280` (e.g. unit tests), decode once at that cap and reuse
        // directly in Stage 6 without a second decode pass.
        let explicitMaxDim = request.maxWorkingDimension
        let shouldSkipUpscale: Bool
        let proxyMaxDim: Int
        if let explicit = explicitMaxDim, explicit > 0, explicit <= 1280 {
            proxyMaxDim = explicit
            shouldSkipUpscale = true
        } else {
            proxyMaxDim = 1024
            shouldSkipUpscale = false
        }

        onProgress("Decoding Alignment Proxies", 0.02)
        var proxyImages: [CGImage] = []
        proxyImages.reserveCapacity(request.assets.count)

        for (index, asset) in request.assets.enumerated() {
            try Task.checkCancellation()
            let loaded: CGImage
            do {
                loaded = try await imageLoader(asset, proxyMaxDim)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw PanoramaError.imageLoadFailed(assetID: asset.id, reason: error.localizedDescription)
            }
            proxyImages.append(loaded)
            let fraction = 0.02 + 0.20 * (Double(index + 1) / Double(request.assets.count))
            onProgress("Decoding Alignment Proxies", fraction)
        }
        metalContext?.ciContext.clearCaches()

        // Stage 2: Pairwise Vision + Harris/ZNCC RANSAC registration, quality gate & MST leveling (0.22 -> 0.42).
        try Task.checkCancellation()
        onProgress("Registering Overlap", 0.24)
        let registration = try PanoramaRegistrationEngine.registerFrames(proxyImages) { regFraction in
            onProgress("Registering Overlap", 0.24 + 0.18 * regFraction)
        }

        // Build downscaled 512 px linear RGB proxies once for vignette/gain estimation and seam finding.
        try Task.checkCancellation()
        var linearProxies: [PanoramaLinearImage] = try proxyImages.enumerated().map { idx, cg in
            try Task.checkCancellation()
            guard let proxy = PanoramaLinearImage.from(cgImage: cg, maxDimension: 512) else {
                throw PanoramaError.renderFailed("Unable to prepare linear proxy for frame \(idx).")
            }
            return proxy
        }

        // Stage 3: 3D Spherical Rotation Bundle Adjustment + Horizon Wave Straightening (0.42 -> 0.52).
        onProgress("3D Bundle & Horizon Straightening", 0.44)
        var proxyLayout = try PanoramaProjectionSolver.buildLayout(
            request: request,
            decodedImages: proxyImages,
            registration: registration,
            linearProxies: linearProxies,
            upscaleFromProxy: 1.0,
            capCanvasToMaxWorkingDimension: shouldSkipUpscale
        )
        onProgress("3D Bundle & Horizon Straightening", 0.52)

        // Stage 4: Joint radial lens vignetting + per-frame (R, G, B) linear gain compensation (0.52 -> 0.62).
        try Task.checkCancellation()
        onProgress("Equalizing Exposure & Vignetting", 0.54)
        let photometric = PanoramaGainCompensator.computeJointGainsAndVignette(
            proxies: linearProxies,
            layout: proxyLayout
        )
        proxyLayout.vignette = photometric.vignette
        for i in 0..<proxyLayout.frames.count {
            proxyLayout.frames[i].linearGain = photometric.frameGains[i]
        }
        onProgress("Equalizing Exposure & Vignetting", 0.62)

        // Exact deterministic layout upscaling (`proxyLayout -> renderLayout`): decode the anchor frame
        // once at full sensor resolution (cached for Stage 6 reuse) to derive the exact native upscale factor.
        let anchorIndex = registration.anchorIndex
        var cachedAnchorImage: CGImage?
        var rawUpscale: Double = 1.0
        if !shouldSkipUpscale {
            try Task.checkCancellation()
            let anchorAsset = request.assets[anchorIndex]
            let fullAnchor: CGImage
            do {
                fullAnchor = try await imageLoader(anchorAsset, explicitMaxDim)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw PanoramaError.imageLoadFailed(assetID: anchorAsset.id, reason: error.localizedDescription)
            }
            metalContext?.ciContext.clearCaches()
            let proxyLongest = Double(max(1, max(proxyImages[anchorIndex].width, proxyImages[anchorIndex].height)))
            let fullLongest = Double(max(1, max(fullAnchor.width, fullAnchor.height)))
            rawUpscale = max(1.0, fullLongest / proxyLongest)
            if rawUpscale > 1.001 {
                cachedAnchorImage = fullAnchor
            }
        }

        let renderLayout: PanoramaCanvasLayout = (rawUpscale > 1.001)
            ? PanoramaProjectionSolver.upscaleLayout(proxyLayout, upscaleFactor: rawUpscale)
            : proxyLayout

        // Stage 5: Optimal 2D Graph-Cut seam finding on `renderLayout` using 512 px linear proxies (0.62 -> 0.72).
        try Task.checkCancellation()
        onProgress("Finding Optimal Graph-Cut Seams", 0.64)
        let seamMap = try PanoramaSeamFinder.computeSeamMap(
            proxies: linearProxies,
            layout: renderLayout
        )
        linearProxies.removeAll(keepingCapacity: false)
        onProgress("Finding Optimal Graph-Cut Seams", 0.72)

        // Stage 6 (Pass 2): Column-Major Streaming 16-Bit Tiled Metal GPU / CPU Multi-Band Blending (0.72 -> 0.90).
        let useStreamingFullRes = rawUpscale > 1.001
        try Task.checkCancellation()
        var renderedOpt: PanoramaRenderedOutput?

        do {
            // Snapshot immutable proxy array only when reusing Pass-1 frames; otherwise release proxies immediately.
            let stage6Proxies: [CGImage] = useStreamingFullRes ? [] : proxyImages
            proxyImages.removeAll(keepingCapacity: false)

            final class OneShotAnchorCache: @unchecked Sendable {
                var image: CGImage?
                init(_ image: CGImage?) { self.image = image }
            }
            let anchorCache = OneShotAnchorCache(cachedAnchorImage)
            cachedAnchorImage = nil

            let streamFrameLoader: (Int) async throws -> CGImage = { idx in
                try Task.checkCancellation()
                if !useStreamingFullRes {
                    return stage6Proxies[idx]
                }
                if idx == anchorIndex, let predecoded = anchorCache.image {
                    anchorCache.image = nil
                    return predecoded
                }
                let asset = request.assets[idx]
                let fullFrame: CGImage
                do {
                    fullFrame = try await self.imageLoader(asset, explicitMaxDim)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    throw PanoramaError.imageLoadFailed(assetID: asset.id, reason: error.localizedDescription)
                }
                self.metalContext?.ciContext.clearCaches()
                return fullFrame
            }

            if let metalBlender = resolveMetalBlender() {
                onProgress("Metal 16-Bit Multi-Band Blending", 0.74)
                renderedOpt = try await metalBlender.render(
                    frameLoader: streamFrameLoader,
                    layout: renderLayout,
                    seamMap: seamMap
                ) { tileFraction in
                    onProgress("Metal 16-Bit Multi-Band Blending", 0.74 + 0.16 * tileFraction)
                }
            } else {
                onProgress("16-Bit Multi-Band Blending (CPU)", 0.74)
                renderedOpt = try await CPUPanoramaTileBlender.render(
                    frameLoader: streamFrameLoader,
                    layout: renderLayout,
                    seamMap: seamMap
                ) { tileFraction in
                    onProgress("16-Bit Multi-Band Blending (CPU)", 0.74 + 0.16 * tileFraction)
                }
            }
            anchorCache.image = nil
        }

        // Stage 7: Fused Mask-First Boundary Warp + Height-Preserving Auto-Crop into ONE Cropped 16-Bit Buffer (0.90 -> 0.99).
        try Task.checkCancellation()
        var cropOrigin = CGPoint.zero
        var boundaryWarpField: PanoramaBoundaryWarpField?
        var finalPixels: [UInt16] = []
        let finalWidth: Int
        let finalHeight: Int

        do {
            guard let rendered = renderedOpt else {
                throw PanoramaError.renderFailed("Missing rendered panorama buffer.")
            }
            let canvasWidth = rendered.width
            let canvasHeight = rendered.height

            var effectiveBoundaryWarp = min(1.0, max(0.0, request.boundaryWarp))
            let preWarpSpans = PanoramaAutoCropper.medianValidSpans(
                coverageMask: rendered.coverageMask,
                width: canvasWidth,
                height: canvasHeight
            )
            if request.autoCrop && preWarpSpans.medianColumnHeight >= 16.0 {
                let rawRect = PanoramaAutoCropper.largestInscribedRectangle(
                    coverageMask: rendered.coverageMask,
                    width: canvasWidth,
                    height: canvasHeight,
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

            // Prepare warp field & lightweight 1 byte/px warped mask FIRST without duplicating the
            // full uncropped 16-bit RGBA canvas.
            var activeMask: [UInt8]
            if effectiveBoundaryWarp > 0.005 {
                onProgress("Computing Boundary Warp", 0.91)
                let prepared = PanoramaBoundaryWarper.prepareFieldAndMask(
                    coverageMask: rendered.coverageMask,
                    width: canvasWidth,
                    height: canvasHeight,
                    amount: effectiveBoundaryWarp,
                    willAutoCrop: request.autoCrop
                )
                boundaryWarpField = prepared.field
                activeMask = prepared.warpedMask
            } else {
                activeMask = rendered.coverageMask
            }

            try Task.checkCancellation()
            let postSpans = (boundaryWarpField != nil)
                ? PanoramaAutoCropper.medianValidSpans(
                    coverageMask: activeMask,
                    width: canvasWidth,
                    height: canvasHeight
                )
                : preWarpSpans

            let targetCropRect: CGRect? = {
                if request.autoCrop {
                    onProgress("Auto-Cropping Warp Borders", 0.93)
                    let minCropHeight = max(8, Int((postSpans.medianColumnHeight * 0.65).rounded()))
                    return PanoramaAutoCropper.largestInscribedRectangle(
                        coverageMask: activeMask,
                        width: canvasWidth,
                        height: canvasHeight,
                        safetyInset: 1,
                        minimumHeight: minCropHeight
                    )
                } else if boundaryWarpField != nil {
                    // Trim empty all-zero outer margin rows/columns outside the aspect-preserving warp target band.
                    return postSpans.tightBounds
                }
                return nil
            }()
            activeMask.removeAll(keepingCapacity: false)

            let cropX: Int
            let cropY: Int
            let cropW: Int
            let cropH: Int
            if let rect = targetCropRect {
                cropX = max(0, min(canvasWidth - 1, Int(rect.minX.rounded())))
                cropY = max(0, min(canvasHeight - 1, Int(rect.minY.rounded())))
                cropW = max(1, min(canvasWidth - cropX, Int(rect.width.rounded())))
                cropH = max(1, min(canvasHeight - cropY, Int(rect.height.rounded())))
            } else {
                cropX = 0
                cropY = 0
                cropW = canvasWidth
                cropH = canvasHeight
            }
            cropOrigin = CGPoint(x: cropX, y: cropY)

            try Task.checkCancellation()
            onProgress("Finalizing 16-Bit Panorama", 0.95)
            if let field = boundaryWarpField {
                // Fused warp + crop: allocate ONLY ONE cropped 16-bit buffer and immediately release uncropped canvas.
                finalPixels = PanoramaBoundaryWarper.resampleCroppedRGBA16(
                    from: rendered,
                    field: field,
                    cropX: cropX,
                    cropY: cropY,
                    cropWidth: cropW,
                    cropHeight: cropH
                )
            } else if cropX > 0 || cropY > 0 || cropW < canvasWidth || cropH < canvasHeight {
                finalPixels = Self.extractCroppedRGBA16(
                    from: rendered.rgba16,
                    sourceWidth: canvasWidth,
                    x: cropX,
                    y: cropY,
                    width: cropW,
                    height: cropH
                )
            } else {
                finalPixels = rendered.rgba16
            }
            finalWidth = cropW
            finalHeight = cropH
            renderedOpt = nil
        }

        let finalImage = try makeDisplayP3CGImage16(
            rgba16: finalPixels,
            width: finalWidth,
            height: finalHeight
        )
        finalPixels.removeAll(keepingCapacity: false)

        // Generate a CoreAnimation/WindowServer-safe (<= 8,192 px) 8-bit Display P3 preview
        // whenever the stitched master exceeds 8,192 px or uses > 8 bits per component.
        let displayPreviewImage: CGImage?
        if max(finalImage.width, finalImage.height) > Self.maxDisplayPreviewDimension
            || finalImage.bitsPerComponent > 8 {
            try Task.checkCancellation()
            onProgress("Building GPU Display Preview", 0.97)
            displayPreviewImage = Self.makeDisplayPreviewImage(
                from: finalImage,
                maxDimension: Self.maxDisplayPreviewDimension
            )
        } else {
            displayPreviewImage = nil
        }

        // Build a disk-backed deep-zoom tile pyramid off `@MainActor` while `finalImage` is still hot
        // in memory so ultra-wide panoramas (> 4,096 px) pan and zoom smoothly at true 1:1 native resolution.
        var tilePyramidURL: URL?
        if max(finalImage.width, finalImage.height) > Self.minTiledPyramidDimension {
            try Task.checkCancellation()
            onProgress("Building Deep-Zoom Tile Pyramid", 0.975)
            let pyramidDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("kestrel-pano-tiles-\(UUID().uuidString)", isDirectory: true)
            do {
                _ = try await PanoramaTilePyramid.buildPyramidAsync(from: finalImage, into: pyramidDir)
                tilePyramidURL = pyramidDir
            } catch is CancellationError {
                try? FileManager.default.removeItem(at: pyramidDir)
                throw CancellationError()
            } catch {
                try? FileManager.default.removeItem(at: pyramidDir)
            }
        }

        // Render diagnostic Alignment & Matched-Features Viewer overlay matching final warp & crop.
        // Reuse the already-downscaled 8-bit Display P3 preview when available to avoid re-rasterizing
        // the full-resolution 16-bit master a second time, passing exact native full dimensions so
        // seam lines, frame footprints, and RANSAC inlier dots project accurately onto the preview.
        try Task.checkCancellation()
        onProgress("Rendering Alignment Map", 0.98)
        let alignmentOverlay = PanoramaAlignmentMapRenderer.render(
            stitchedImage: displayPreviewImage ?? finalImage,
            layout: renderLayout,
            seamMap: seamMap,
            registration: registration,
            boundaryWarpField: boundaryWarpField,
            cropOrigin: cropOrigin,
            fullWidth: finalImage.width,
            fullHeight: finalImage.height
        )

        let elapsed = CFAbsoluteTimeGetCurrent() - startTime
        onProgress("Completed", 1.0)

        return PanoramaResult(
            groupID: request.groupID,
            stitchedImage: finalImage,
            resolvedProjection: renderLayout.resolvedProjection,
            pixelWidth: finalImage.width,
            pixelHeight: finalImage.height,
            elapsedSeconds: elapsed,
            alignmentMapImage: alignmentOverlay.image,
            matchedFeatureCount: alignmentOverlay.matchedFeatureCount,
            displayPreviewImage: displayPreviewImage,
            tilePyramidURL: tilePyramidURL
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

    /// Immutable reference-counted holder keeping a 16-bit RGBA pixel buffer alive for a zero-copy
    /// `CGDataProvider` without duplicating multi-gigabyte panorama pixel buffers.
    private final class OwnedUInt16PixelBuffer: @unchecked Sendable {
        let pixels: [UInt16]
        let baseAddress: UnsafeRawPointer
        let byteCount: Int

        init?(_ pixels: [UInt16], minimumBytes: Int) {
            let totalBytes = pixels.count * MemoryLayout<UInt16>.stride
            guard totalBytes >= minimumBytes, minimumBytes > 0 else { return nil }
            self.pixels = pixels
            self.byteCount = minimumBytes
            guard let ptr = self.pixels.withUnsafeBytes({ $0.baseAddress }) else {
                return nil
            }
            self.baseAddress = ptr
        }
    }

    /// Wraps a tightly packed 16-bit Display P3 RGBA pixel array into an immutable `CGImage`
    /// zero-copy via `CGDataProvider(dataInfo:data:size:releaseData:)`.
    private func makeDisplayP3CGImage16(rgba16: [UInt16], width: Int, height: Int) throws -> CGImage {
        try autoreleasepool {
            guard width > 0, height > 0 else {
                throw PanoramaError.invalidCanvasBounds(width: width, height: height)
            }
            let bytesPerRow = width * 8
            let expectedBytes = bytesPerRow * height
            guard let box = OwnedUInt16PixelBuffer(rgba16, minimumBytes: expectedBytes) else {
                throw PanoramaError.renderFailed("Insufficient 16-bit pixel buffer for stitched panorama (\(width) × \(height)).")
            }

            let colorSpace = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
            let unmanaged = Unmanaged.passRetained(box)
            guard let provider = CGDataProvider(
                dataInfo: unmanaged.toOpaque(),
                data: box.baseAddress,
                size: box.byteCount,
                releaseData: { info, _, _ in
                    guard let info else { return }
                    Unmanaged<OwnedUInt16PixelBuffer>.fromOpaque(info).release()
                }
            ) else {
                unmanaged.release()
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
                bytesPerRow: bytesPerRow,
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

    /// Rasterizes a stitched panorama into a CoreAnimation-safe (`<= maxDimension` px) 8-bit
    /// Display P3 premultiplied RGBA `CGImage` for responsive GPU viewport display, preserving
    /// exact aspect ratio.
    private static func makeDisplayPreviewImage(
        from source: CGImage,
        maxDimension: Int = maxDisplayPreviewDimension
    ) -> CGImage? {
        DisplayPreviewHelper.makeDisplayPreviewImage(from: source, maxDimension: maxDimension)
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
                            from: ciImage.extent.integral,
                            format: .RGBA16,
                            colorSpace: displayP3,
                            deferred: false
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
                    let nativeLongest: Int = {
                        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
                            return TextureUploadHelper.maxMetalTextureDimension
                        }
                        let pw = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
                        let ph = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
                        let longest = max(pw, ph)
                        return longest > 0 ? longest : TextureUploadHelper.maxMetalTextureDimension
                    }()
                    let options: [CFString: Any] = [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceThumbnailMaxPixelSize: nativeLongest,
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
