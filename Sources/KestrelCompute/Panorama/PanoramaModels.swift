import CoreGraphics
import Foundation
import simd
import KestrelCore

/// Errors thrown by `MetalPanoramaService` during panorama stitching.
public enum PanoramaError: Error, LocalizedError, Sendable {
    /// Fewer than two input frames were supplied for stitching.
    case insufficientFrames
    /// A requested frame could not be decoded from disk or through the injected image loader.
    case imageLoadFailed(assetID: String, reason: String)
    /// Pairwise registration could not align the supplied frames with sufficient confidence.
    case registrationFailed(String)
    /// Projected panorama bounds are invalid or exceed safe rendering limits.
    case invalidCanvasBounds(width: Int, height: Int)
    /// Metal or CPU blending failed to produce the final image buffer.
    case renderFailed(String)

    public var errorDescription: String? {
        switch self {
        case .insufficientFrames:
            return "Panorama stitching requires at least two overlapping frames."
        case let .imageLoadFailed(assetID, reason):
            return "Failed to load panorama frame '\(assetID)': \(reason)"
        case let .registrationFailed(reason):
            return "Failed to register panorama frames: \(reason)"
        case let .invalidCanvasBounds(width, height):
            return "Computed panorama canvas bounds (\(width) × \(height)) are invalid."
        case let .renderFailed(reason):
            return "Panorama rendering failed: \(reason)"
        }
    }
}

/// Internal projection integer codes shared with `PanoramaShaders` MSL compute kernels.
internal enum PanoramaProjectionCode: Int32, Sendable {
    case planar = 0
    case cylindrical = 1
    case spherical = 2

    /// Initializes a shader code from a resolved `PanoramaProjection`.
    ///
    /// Args:
    ///   projection: Concrete projection (`.planar`, `.cylindrical`, or `.spherical`).
    init(resolved projection: PanoramaProjection) {
        switch projection {
        case .planar, .auto:
            self = .planar
        case .cylindrical:
            self = .cylindrical
        case .spherical:
            self = .spherical
        }
    }
}

/// Single RANSAC inlier feature correspondence between two panorama frames in full-resolution pixel coordinates.
internal struct PanoramaFeatureMatch: Sendable {
    /// Source/moving frame index (`fromIndex`).
    let fromIndex: Int
    /// Reference/destination frame index (`toIndex`).
    let toIndex: Int
    /// Feature point `(x, y)` in `fromIndex` full-resolution pixels.
    let fromPoint: SIMD2<Double>
    /// Matched feature point `(x, y)` in `toIndex` full-resolution pixels.
    let toPoint: SIMD2<Double>
    /// Zero-mean normalized cross-correlation (ZNCC) match score in `[0, 1]`.
    let confidence: Float
}

/// Shared smooth radial lens vignetting falloff model `V(r) = 1 + c1 * r^2 + c2 * r^4`,
/// where `r` is normalized distance from frame center to image corner in `[0, 1]`.
internal struct PanoramaVignetteParams: Sendable {
    /// Quadratic radial falloff coefficient `c1`.
    let c1: Float
    /// Quartic radial falloff coefficient `c2`.
    let c2: Float

    /// Identity (no vignetting correction).
    static let identity = PanoramaVignetteParams(c1: 0.0, c2: 0.0)

    /// Evaluates the clamped multiplicative inverse-vignette gain `1 / V(r) ∈ [0.80, 1.45]`.
    ///
    /// Args:
    ///   rSquared: Normalized squared radius `r^2 ∈ [0, 1]`.
    ///
    /// Returns:
    ///   Safe multiplicative irradiance correction factor in `[0.80, 1.45]`.
    @inline(__always)
    func inverseGain(rSquared: Float) -> Float {
        let r2 = max(0.0, min(1.0, rSquared))
        let v = 1.0 + c1 * r2 + c2 * (r2 * r2)
        return max(0.80, min(1.45, 1.0 / max(v, 0.25)))
    }
}

/// Per-frame geometric placement, 3D camera rotation, and photometric gain in the stitched panorama canvas.
internal struct PanoramaFrameGeometry: Sendable {
    /// Zero-based index of the source frame in the ordered input array.
    let index: Int
    /// Source image width in pixels.
    let sourceWidth: Int
    /// Source image height in pixels.
    let sourceHeight: Int
    /// Planar forward homography mapping source pixels to unrotated canvas coordinates.
    let forwardHomography: simd_double3x3
    /// Planar inverse homography mapping unrotated canvas coordinates to source pixels.
    let inverseHomography: simd_double3x3
    /// 3D camera-to-world rotation matrix `R_i ∈ SO(3)` (after bundle adjustment and wave straightening).
    let rotationMatrix: simd_double3x3
    /// Effective focal length in this frame's source pixel units (accounts for mixed frame dimensions).
    let sourceFocalLengthPixels: Double
    /// Scale factor mapping source pixels into working canvas pixel units.
    let frameScale: Double
    /// Per-channel `(R, G, B)` linear exposure/white-balance gain scalar.
    var linearGain: SIMD3<Float>
    /// Axis-aligned bounding box of this frame in final rotated output canvas pixels.
    var canvasBounds: CGRect
}

/// Complete resolved geometric layout for a stitched panorama canvas.
internal struct PanoramaCanvasLayout: Sendable {
    /// Concrete resolved projection (never `.auto`).
    let resolvedProjection: PanoramaProjection
    /// Output canvas width in pixels before optional boundary warp and auto-crop.
    let canvasWidth: Int
    /// Output canvas height in pixels before optional boundary warp and auto-crop.
    let canvasHeight: Int
    /// Effective focal length in working canvas pixels (cylinder/sphere radius).
    let focalLengthPixels: Double
    /// Combined post-projection horizon rotation angle in radians.
    let horizonRadians: Double
    /// Output canvas center X coordinate (`canvasWidth * 0.5`).
    let canvasCenterX: Double
    /// Output canvas center Y coordinate (`canvasHeight * 0.5`).
    let canvasCenterY: Double
    /// Unrotated projection bounds center X coordinate.
    let unrotatedCenterX: Double
    /// Unrotated projection bounds center Y coordinate.
    let unrotatedCenterY: Double
    /// Estimated total horizontal field of view in degrees.
    let estimatedHorizontalFOVDegrees: Double
    /// Estimated total vertical field of view in degrees.
    let estimatedVerticalFOVDegrees: Double
    /// Shared radial lens vignetting compensation parameters across the sweep.
    var vignette: PanoramaVignetteParams
    /// Per-frame geometry descriptors ordered by input frame index.
    var frames: [PanoramaFrameGeometry]
}

/// Lightweight linear RGBA float image buffer used for proxy warping, gain estimation, seam finding, and CPU fallback.
internal struct PanoramaLinearImage: Sendable {
    let width: Int
    let height: Int
    /// Interleaved linear RGBA float pixels (`4 * width * height` elements).
    var pixels: [Float]

    /// Creates an empty zero-initialized linear RGBA image buffer.
    ///
    /// Args:
    ///   width: Buffer width in pixels.
    ///   height: Buffer height in pixels.
    init(width: Int, height: Int) {
        self.width = max(1, width)
        self.height = max(1, height)
        self.pixels = [Float](repeating: 0, count: self.width * self.height * 4)
    }

    /// Creates a linear RGBA float image buffer from a `CGImage` using a 16-bit Display P3 rasterizer
    /// so 16-bit RAW inputs preserve full tonal precision without 8-bit quantization.
    ///
    /// Args:
    ///   cgImage: Source CoreGraphics image (8-bit or 16-bit).
    ///   maxDimension: Optional longest-edge cap in pixels (`nil` keeps original size).
    ///
    /// Returns:
    ///   A linear-light float32 RGBA image buffer, or `nil` if rasterization fails.
    static func from(cgImage: CGImage, maxDimension: Int? = nil) -> PanoramaLinearImage? {
        autoreleasepool {
            let srcW = cgImage.width
            let srcH = cgImage.height
            guard srcW > 0, srcH > 0 else { return nil }

            var dstW = srcW
            var dstH = srcH
            if let maxDim = maxDimension, maxDim > 0 {
                let longest = max(srcW, srcH)
                if longest > maxDim {
                    let scale = Double(maxDim) / Double(longest)
                    dstW = max(1, Int((Double(srcW) * scale).rounded()))
                    dstH = max(1, Int((Double(srcH) * scale).rounded()))
                }
            }

            let colorSpace = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
            var rgba16 = [UInt16](repeating: 0, count: dstW * dstH * 4)
            let bitmapInfo = CGBitmapInfo(
                rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue
            )
            let rendered: Bool = rgba16.withUnsafeMutableBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return false }
                guard let ctx = CGContext(
                    data: base,
                    width: dstW,
                    height: dstH,
                    bitsPerComponent: 16,
                    bytesPerRow: dstW * 8,
                    space: colorSpace,
                    bitmapInfo: bitmapInfo.rawValue
                ) else {
                    return false
                }
                ctx.interpolationQuality = .high
                ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: dstW, height: dstH))
                return true
            }
            guard rendered else { return nil }

            var image = PanoramaLinearImage(width: dstW, height: dstH)
            let pixelCount = dstW * dstH
            let inv65535: Float = 1.0 / 65535.0
            image.pixels.withUnsafeMutableBufferPointer { dst in
                rgba16.withUnsafeBufferPointer { src in
                    for i in 0..<pixelCount {
                        let base = i * 4
                        let a = Float(src[base + 3]) * inv65535
                        if a > 1e-4 {
                            let invA = 1.0 / a
                            let r = min(1.0, Float(src[base + 0]) * inv65535 * invA)
                            let g = min(1.0, Float(src[base + 1]) * inv65535 * invA)
                            let b = min(1.0, Float(src[base + 2]) * inv65535 * invA)
                            dst[base + 0] = sRGBToLinear(r)
                            dst[base + 1] = sRGBToLinear(g)
                            dst[base + 2] = sRGBToLinear(b)
                            dst[base + 3] = a
                        } else {
                            dst[base + 0] = 0
                            dst[base + 1] = 0
                            dst[base + 2] = 0
                            dst[base + 3] = 0
                        }
                    }
                }
            }
            return image
        }
    }

    /// Bilinearly samples linear RGBA at continuous pixel coordinates `(x, y)` in top-left space.
    ///
    /// Args:
    ///   x: Continuous horizontal pixel coordinate.
    ///   y: Continuous vertical pixel coordinate.
    ///
    /// Returns:
    ///   Interpolated linear RGBA vector, or zero if outside valid pixel bounds.
    @inline(__always)
    func sampleBilinear(x: Double, y: Double) -> SIMD4<Float> {
        guard x >= 0.0, y >= 0.0, x <= Double(width - 1), y <= Double(height - 1) else {
            return SIMD4<Float>(0, 0, 0, 0)
        }
        let x0 = Int(floor(x))
        let y0 = Int(floor(y))
        let x1 = min(x0 + 1, width - 1)
        let y1 = min(y0 + 1, height - 1)
        let fx = Float(x - Double(x0))
        let fy = Float(y - Double(y0))
        let w00 = (1 - fx) * (1 - fy)
        let w10 = fx * (1 - fy)
        let w01 = (1 - fx) * fy
        let w11 = fx * fy

        let i00 = (y0 * width + x0) * 4
        let i10 = (y0 * width + x1) * 4
        let i01 = (y1 * width + x0) * 4
        let i11 = (y1 * width + x1) * 4

        let r = pixels[i00] * w00 + pixels[i10] * w10 + pixels[i01] * w01 + pixels[i11] * w11
        let g = pixels[i00 + 1] * w00 + pixels[i10 + 1] * w10 + pixels[i01 + 1] * w01 + pixels[i11 + 1] * w11
        let b = pixels[i00 + 2] * w00 + pixels[i10 + 2] * w10 + pixels[i01 + 2] * w01 + pixels[i11 + 2] * w11
        let a = pixels[i00 + 3] * w00 + pixels[i10 + 3] * w10 + pixels[i01 + 3] * w01 + pixels[i11 + 3] * w11
        return SIMD4<Float>(r, g, b, a)
    }

    /// Anti-ringing Catmull-Rom bicubic sample at continuous pixel coordinates `(x, y)`.
    ///
    /// Clamps reconstructed RGB gently against the local 2×2 bilinear neighborhood to preserve
    /// crisp feather/foliage detail without overshoot halos along high-contrast sky silhouettes.
    ///
    /// Args:
    ///   x: Continuous horizontal pixel coordinate.
    ///   y: Continuous vertical pixel coordinate.
    ///
    /// Returns:
    ///   Bicubic interpolated linear RGBA vector, or zero if outside valid pixel bounds.
    @inline(__always)
    func sampleCatmullRom(x: Double, y: Double) -> SIMD4<Float> {
        guard x >= 0.0, y >= 0.0, x <= Double(width - 1), y <= Double(height - 1) else {
            return SIMD4<Float>(0, 0, 0, 0)
        }
        let ix = Int(floor(x))
        let iy = Int(floor(y))
        let fx = Float(x - Double(ix))
        let fy = Float(y - Double(iy))

        @inline(__always)
        func crWeights(_ t: Float) -> SIMD4<Float> {
            let t2 = t * t
            let t3 = t2 * t
            return SIMD4<Float>(
                -0.5 * t + t2 - 0.5 * t3,
                1.0 - 2.5 * t2 + 1.5 * t3,
                0.5 * t + 2.0 * t2 - 1.5 * t3,
                -0.5 * t2 + 0.5 * t3
            )
        }

        let wx = crWeights(fx)
        let wy = crWeights(fy)

        var sum = SIMD4<Float>.zero
        var minRGB = SIMD3<Float>(repeating: Float.greatestFiniteMagnitude)
        var maxRGB = SIMD3<Float>(repeating: -Float.greatestFiniteMagnitude)

        for j in 0..<4 {
            let yy = max(0, min(height - 1, iy + j - 1))
            let row = yy * width
            let wyj = wy[j]
            for i in 0..<4 {
                let xx = max(0, min(width - 1, ix + i - 1))
                let idx = (row + xx) * 4
                let px = SIMD4<Float>(pixels[idx], pixels[idx + 1], pixels[idx + 2], pixels[idx + 3])
                sum += px * (wx[i] * wyj)
                if (i == 1 || i == 2) && (j == 1 || j == 2) {
                    let rgb = SIMD3<Float>(px.x, px.y, px.z)
                    minRGB = simd_min(minRGB, rgb)
                    maxRGB = simd_max(maxRGB, rgb)
                }
            }
        }

        // Anti-ringing clamp to local 2x2 range (2% overshoot allowance keeps crisp micro-contrast).
        let margin = (maxRGB - minRGB) * 0.02
        let clampedRGB = simd_clamp(
            SIMD3<Float>(sum.x, sum.y, sum.z),
            simd_max(SIMD3<Float>.zero, minRGB - margin),
            maxRGB + margin
        )
        let alpha = max(0.0, min(1.0, sum.w))
        return SIMD4<Float>(clampedRGB.x, clampedRGB.y, clampedRGB.z, alpha)
    }

    /// Converts a single sRGB/Display P3 gamma-encoded float in `[0, 1]` to linear light.
    ///
    /// Args:
    ///   encoded: Gamma-encoded component in `[0, 1]`.
    ///
    /// Returns:
    ///   Linear-light component in `[0, 1]`.
    @inline(__always)
    static func sRGBToLinear(_ encoded: Float) -> Float {
        let v = max(0.0, min(1.0, encoded))
        if v <= 0.04045 {
            return v / 12.92
        } else {
            return pow((v + 0.055) / 1.055, 2.4)
        }
    }

    /// Precomputed 8-bit sRGB/Display P3 transfer curve to linear light lookup table.
    static let sRGBToLinearLUT: [Float] = {
        (0..<256).map { i in
            sRGBToLinear(Float(i) / 255.0)
        }
    }()

    /// Converts a single linear light component in `[0, 1]` to Display P3 / sRGB gamma-encoded byte `[0, 255]`.
    ///
    /// Args:
    ///   linear: Linear light channel intensity.
    ///
    /// Returns:
    ///   Gamma-encoded 8-bit unsigned byte.
    @inline(__always)
    static func linearToSRGBByte(_ linear: Float) -> UInt8 {
        let clamped = max(0.0, min(1.0, linear))
        let encoded: Float
        if clamped <= 0.0031308 {
            encoded = clamped * 12.92
        } else {
            encoded = 1.055 * pow(clamped, 1.0 / 2.4) - 0.055
        }
        return UInt8(max(0, min(255, Int((encoded * 255.0).rounded()))))
    }

    /// Converts a single linear light component in `[0, 1]` to Display P3 / sRGB 16-bit unsigned integer `[0, 65535]`.
    ///
    /// Args:
    ///   linear: Linear light channel intensity.
    ///
    /// Returns:
    ///   Gamma-encoded 16-bit unsigned integer.
    @inline(__always)
    static func linearToSRGBUInt16(_ linear: Float) -> UInt16 {
        let clamped = max(0.0, min(1.0, linear))
        let encoded: Float
        if clamped <= 0.0031308 {
            encoded = clamped * 12.92
        } else {
            encoded = 1.055 * pow(clamped, 1.0 / 2.4) - 0.055
        }
        return UInt16(max(0, min(65535, Int((encoded * 65535.0).rounded()))))
    }
}

/// GPU uniform layout passed to `panoWarpFrame` in `PanoramaShaders.swift`.
///
/// Note: Packed strictly with 16-byte `SIMD4` fields (`160` bytes total) so Swift and MSL
/// memory layouts match identically with zero compiler-inserted padding.
internal struct PanoramaWarpUniforms: Sendable {
    static let expectedMetalStride: Int = 160

    /// Column 0 of inverse homography (planar) or `R_i^T` (cylindrical/spherical).
    var invHCol0: SIMD4<Float>
    /// Column 1 of inverse homography (planar) or `R_i^T` (cylindrical/spherical).
    var invHCol1: SIMD4<Float>
    /// Column 2 of inverse homography (planar) or `R_i^T` (cylindrical/spherical).
    var invHCol2: SIMD4<Float>
    /// `(gainR, gainG, gainB, frameScale)`.
    var gainAndScale: SIMD4<Float>
    /// `(canvasFocalLength, sourceFocalLength, 0, 0)`.
    var projParams: SIMD4<Float>
    /// `(0, horizonCos, horizonSin, 0)`.
    var rollAndHorizon: SIMD4<Float>
    /// `(canvasCenterX, canvasCenterY, unrotatedCenterX, unrotatedCenterY)`.
    var canvasCenters: SIMD4<Float>
    /// `(vignetteC1, vignetteC2, invHalfDiagSq, 0)`.
    var vignetteParams: SIMD4<Float>
    /// `(tileOriginX, tileOriginY, srcWidth, srcHeight)`.
    var tileAndSrc: SIMD4<Int32>
    /// `(projectionMode: 0=planar, 1=cyl, 2=sph; tileW; tileH; srcIsLinear)`.
    var modeAndFlags: SIMD4<Int32>
}

/// GPU uniform layout passed to `panoBuildSeamWeight` in `PanoramaShaders.swift`.
///
/// Note: Packed strictly with 16-byte `SIMD4` fields (`48` bytes total).
internal struct PanoramaSeamMaskUniforms: Sendable {
    static let expectedMetalStride: Int = 48

    var tileOriginAndSize: SIMD4<Int32>
    var seamSizeAndFrame: SIMD4<Int32>
    var canvasToSeamScale: SIMD4<Float>
}
