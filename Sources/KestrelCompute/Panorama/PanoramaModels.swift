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

/// Per-frame geometric placement and photometric gain in the stitched panorama canvas.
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
    /// Cylindrical/spherical center X offset in unrotated canvas coordinates.
    let projectedOffsetX: Double
    /// Cylindrical/spherical center Y offset in unrotated canvas coordinates.
    let projectedOffsetY: Double
    /// Local roll angle in radians for cylindrical/spherical alignment refinement.
    let localRollRadians: Double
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
    /// Output canvas width in pixels before optional auto-crop.
    let canvasWidth: Int
    /// Output canvas height in pixels before optional auto-crop.
    let canvasHeight: Int
    /// Effective focal length in working canvas pixels.
    let focalLengthPixels: Double
    /// Combined horizon leveling angle (automatic drift leveling + user `horizonAngleDegrees`) in radians.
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

    /// Creates a linear RGBA image buffer from a `CGImage`, optionally downscaling to `maxDimension`.
    ///
    /// Args:
    ///   cgImage: Source CoreGraphics image.
    ///   maxDimension: Optional longest-edge cap in pixels (`nil` keeps original size).
    ///
    /// Returns:
    ///   A linear-light float32 RGBA image buffer, or `nil` if rasterization fails.
    static func from(cgImage: CGImage, maxDimension: Int? = nil) -> PanoramaLinearImage? {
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
        var rgba8 = [UInt8](repeating: 0, count: dstW * dstH * 4)
        let rendered: Bool = rgba8.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return false }
            guard let ctx = CGContext(
                data: base,
                width: dstW,
                height: dstH,
                bitsPerComponent: 8,
                bytesPerRow: dstW * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            ) else {
                return false
            }
            ctx.interpolationQuality = .high
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: dstW, height: dstH))
            return true
        }
        guard rendered else { return nil }

        var image = PanoramaLinearImage(width: dstW, height: dstH)
        let lut = sRGBToLinearLUT
        let pixelCount = dstW * dstH
        image.pixels.withUnsafeMutableBufferPointer { dst in
            rgba8.withUnsafeBufferPointer { src in
                for i in 0..<pixelCount {
                    let base = i * 4
                    let a = Float(src[base + 3]) / 255.0
                    if a > 1e-4 {
                        let invA = 1.0 / a
                        let r = min(255, Int((Float(src[base + 0]) * invA).rounded()))
                        let g = min(255, Int((Float(src[base + 1]) * invA).rounded()))
                        let b = min(255, Int((Float(src[base + 2]) * invA).rounded()))
                        dst[base + 0] = lut[r]
                        dst[base + 1] = lut[g]
                        dst[base + 2] = lut[b]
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

    /// Precomputed 8-bit sRGB/Display P3 transfer curve to linear light lookup table.
    static let sRGBToLinearLUT: [Float] = {
        (0..<256).map { i in
            let v = Float(i) / 255.0
            if v <= 0.04045 {
                return v / 12.92
            } else {
                return pow((v + 0.055) / 1.055, 2.4)
            }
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
}

/// GPU uniform layout passed to `panoWarpFrame` in `PanoramaShaders.swift`.
///
/// Note: Packed strictly with 16-byte `SIMD4` fields (`144` bytes total) so Swift and MSL
/// memory layouts match identically with zero compiler-inserted padding.
internal struct PanoramaWarpUniforms: Sendable {
    static let expectedMetalStride: Int = 144

    var invHCol0: SIMD4<Float>
    var invHCol1: SIMD4<Float>
    var invHCol2: SIMD4<Float>
    var gainAndScale: SIMD4<Float>
    var projParams: SIMD4<Float>
    var rollAndHorizon: SIMD4<Float>
    var canvasCenters: SIMD4<Float>
    var tileAndSrc: SIMD4<Int32>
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
