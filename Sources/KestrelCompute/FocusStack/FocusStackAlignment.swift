import Accelerate
import CoreGraphics
import Foundation
import simd
import Vision

/// Alignment transform mapping anchor-canvas pixel coordinates into a source slice's pixel coordinates,
/// together with photometric exposure equalization gain.
public struct FocusStackAlignmentTransform: Sendable, Equatable {
    /// Inverse `3 × 3` projective/similarity matrix mapping anchor `(x, y, 1)` to source slice `(sx, sy, 1)`.
    public let invTransform: simd_float3x3

    /// Multiplicative exposure equalization gain relative to the anchor slice.
    public let exposureGain: Float

    /// Robust mean absolute photometric residual in `[0, 1]` after alignment (lower is tighter).
    public let residualScore: Float

    /// Whether this transform is exact identity (anchor slice).
    public let isIdentity: Bool

    /// Identity transform with unit exposure gain.
    public static let identity = FocusStackAlignmentTransform(
        invTransform: matrix_identity_float3x3,
        exposureGain: 1.0,
        residualScore: 0.0,
        isIdentity: true
    )

    /// Creates an alignment transform payload.
    ///
    /// Args:
    ///   invTransform: Inverse `3 × 3` homography/similarity matrix from anchor pixels to source pixels.
    ///   exposureGain: Multiplicative exposure gain clamped to a safe range.
    ///   residualScore: Post-alignment robust photometric residual.
    ///   isIdentity: `true` if the slice requires no resampling (anchor frame).
    public init(
        invTransform: simd_float3x3,
        exposureGain: Float = 1.0,
        residualScore: Float = 0.0,
        isIdentity: Bool = false
    ) {
        self.invTransform = invTransform
        self.exposureGain = exposureGain
        self.residualScore = residualScore
        self.isIdentity = isIdentity
    }
}

/// Compact downscaled grayscale representation of a single slice used for memory-bounded
/// pairwise alignment (~0.5–1.0 MB per active buffer, so peak alignment RAM stays `O(1)`).
internal struct AlignmentProxy: Sendable {
    let width: Int
    let height: Int
    let fullWidth: Int
    let fullHeight: Int
    let luma: [Float]
    let cgImage: CGImage

    /// Builds a downscaled `AlignmentProxy` from any `CGImage`.
    ///
    /// Args:
    ///   image: Source `CGImage` (already orientation-corrected).
    ///   maxDimension: Maximum longest edge for registration proxy (default `640` px).
    ///
    /// Returns:
    ///   Compact grayscale proxy + matching `CGImage` for Vision registration.
    static func make(from image: CGImage, maxDimension: Int = 640) -> AlignmentProxy? {
        let fullW = image.width
        let fullH = image.height
        guard fullW > 0, fullH > 0 else { return nil }

        let maxSide = max(fullW, fullH)
        let scale = maxSide > maxDimension ? Double(maxDimension) / Double(maxSide) : 1.0
        let w = max(8, Int((Double(fullW) * scale).rounded()))
        let h = max(8, Int((Double(fullH) * scale).rounded()))

        let graySpace = CGColorSpaceCreateDeviceGray()
        var bytes = [UInt8](repeating: 0, count: w * h)
        let created: CGImage? = bytes.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress,
                  let ctx = CGContext(
                    data: base,
                    width: w,
                    height: h,
                    bitsPerComponent: 8,
                    bytesPerRow: w,
                    space: graySpace,
                    bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else {
                return nil
            }
            ctx.interpolationQuality = .medium
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return ctx.makeImage()
        }

        guard let proxyCG = created else { return nil }

        var luma = [Float](repeating: 0, count: w * h)
        vDSP_vfltu8(bytes, 1, &luma, 1, vDSP_Length(w * h))
        var inv255: Float = 1.0 / 255.0
        vDSP_vsmul(luma, 1, &inv255, &luma, 1, vDSP_Length(w * h))

        return AlignmentProxy(
            width: w,
            height: h,
            fullWidth: fullW,
            fullHeight: fullH,
            luma: luma,
            cgImage: proxyCG
        )
    }

    /// Builds a downscaled `AlignmentProxy` directly from a Float32 RGBA planar/interleaved buffer.
    static func makeFromRGBAFloat(
        rgba: [Float],
        fullWidth: Int,
        fullHeight: Int,
        maxDimension: Int = 640
    ) -> AlignmentProxy? {
        guard fullWidth > 0, fullHeight > 0, rgba.count >= fullWidth * fullHeight * 4 else { return nil }
        let maxSide = max(fullWidth, fullHeight)
        let scale = maxSide > maxDimension ? Double(maxDimension) / Double(maxSide) : 1.0
        let w = max(8, Int((Double(fullWidth) * scale).rounded()))
        let h = max(8, Int((Double(fullHeight) * scale).rounded()))

        var luma = [Float](repeating: 0, count: w * h)
        var bytes = [UInt8](repeating: 0, count: w * h)
        let sx = Double(fullWidth) / Double(w)
        let sy = Double(fullHeight) / Double(h)

        for y in 0..<h {
            let srcY = min(fullHeight - 1, Int((Double(y) + 0.5) * sy))
            let rowOff = srcY * fullWidth
            for x in 0..<w {
                let srcX = min(fullWidth - 1, Int((Double(x) + 0.5) * sx))
                let idx = (rowOff + srcX) * 4
                let r = max(0, min(1, rgba[idx]))
                let g = max(0, min(1, rgba[idx + 1]))
                let b = max(0, min(1, rgba[idx + 2]))
                let lum = 0.2126 * r + 0.7152 * g + 0.0722 * b
                let dstIdx = y * w + x
                luma[dstIdx] = lum
                bytes[dstIdx] = UInt8(max(0, min(255, Int((lum * 255.0).rounded()))))
            }
        }

        let graySpace = CGColorSpaceCreateDeviceGray()
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let proxyCG = CGImage(
                width: w,
                height: h,
                bitsPerComponent: 8,
                bitsPerPixel: 8,
                bytesPerRow: w,
                space: graySpace,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
              ) else {
            return nil
        }

        return AlignmentProxy(
            width: w,
            height: h,
            fullWidth: fullWidth,
            fullHeight: fullHeight,
            luma: luma,
            cgImage: proxyCG
        )
    }
}

/// Multi-scale hybrid Vision + Lucas-Kanade similarity/homography slice aligner.
///
/// Handles both handheld camera translation/roll and lens focus-breathing scale magnification
/// while enforcing strict geometric sanity bounds so shallow-DOF bokeh never causes warp blowups.
public enum FocusStackAligner {

    /// Estimates the inverse alignment transform mapping `reference` coordinates to `moving` coordinates
    /// in proxy space, combining Vision registration with multi-scale Gauss-Newton similarity refinement
    /// (translation + focus-breathing scale + rotation).
    ///
    /// Args:
    ///   moving: Downscaled proxy of the slice to align.
    ///   reference: Downscaled proxy of the neighbor or anchor reference slice.
    ///   initialProxyInv: Optional prior inverse transform in proxy coordinates (e.g., from previous slice).
    ///
    /// Returns:
    ///   Inverse `3 × 3` matrix in `reference` proxy pixel coordinates and its robust residual score.
    internal static func estimateProxyInverseTransform(
        moving: AlignmentProxy,
        reference: AlignmentProxy,
        initialProxyInv: simd_float3x3 = matrix_identity_float3x3
    ) -> (invTransform: simd_float3x3, residual: Float) {
        let w = reference.width
        let h = reference.height
        let identityScore = evaluateRobustResidual(
            moving: moving,
            reference: reference,
            invTransform: matrix_identity_float3x3
        )

        var bestInv = matrix_identity_float3x3
        var bestScore = identityScore

        // Candidate 0: Prior transform (when chaining from neighbor)
        if initialProxyInv != matrix_identity_float3x3 && isGeometricallyPlausible(initialProxyInv, width: w, height: h) {
            let s = evaluateRobustResidual(moving: moving, reference: reference, invTransform: initialProxyInv)
            if s < bestScore {
                bestInv = initialProxyInv
                bestScore = s
            }
        }

        // Candidate 1: Vision Translational Registration (handles larger handheld shifts)
        if let visionTrans = visionTranslationInverse(moving: moving, reference: reference),
           isGeometricallyPlausible(visionTrans, width: w, height: h) {
            let s = evaluateRobustResidual(moving: moving, reference: reference, invTransform: visionTrans)
            if s < bestScore * 0.995 {
                bestInv = visionTrans
                bestScore = s
            }
        }

        // Candidate 2: Vision Homographic Registration (captures scale + perspective when well-conditioned)
        if let visionHomo = visionHomographyInverse(moving: moving, reference: reference),
           isGeometricallyPlausible(visionHomo, width: w, height: h) {
            let s = evaluateRobustResidual(moving: moving, reference: reference, invTransform: visionHomo)
            if s < bestScore * 0.990 {
                bestInv = visionHomo
                bestScore = s
            }
        }

        // Candidate 3: Multi-scale 4-DOF Similarity Gauss-Newton refinement (tx, ty, focus-breathing scale, rotation)
        // Seeded from the best coarse candidate above so it converges rapidly even for large focus-breathing shifts.
        let refined = refineSimilarityPyramid(
            moving: moving,
            reference: reference,
            seedInv: bestInv
        )
        if isGeometricallyPlausible(refined, width: w, height: h) {
            let s = evaluateRobustResidual(moving: moving, reference: reference, invTransform: refined)
            if s < bestScore * 0.995 {
                bestInv = refined
                bestScore = s
            }
        }

        // Stability guard: if residual improvement over identity is negligible (<0.2%), snap to identity
        // to avoid unnecessary resampling softness on tripod-locked identical frames.
        if bestInv != matrix_identity_float3x3 && bestScore >= identityScore * 0.998 {
            return (matrix_identity_float3x3, identityScore)
        }

        return (bestInv, bestScore)
    }

    /// Lifts a proxy-space inverse transform into full working-resolution pixel coordinates and
    /// computes a robust photometric exposure equalization gain against the anchor proxy.
    ///
    /// Args:
    ///   proxyInv: Inverse `3 × 3` matrix in proxy pixel coordinates (anchor proxy -> moving proxy).
    ///   anchor: Anchor slice proxy.
    ///   moving: Moving slice proxy.
    ///   workingWidth: Full working canvas width in pixels.
    ///   workingHeight: Full working canvas height in pixels.
    ///   sourceWidth: Decoded moving slice width in pixels.
    ///   sourceHeight: Decoded moving slice height in pixels.
    ///   residual: Robust alignment residual.
    ///
    /// Returns:
    ///   Full-resolution `FocusStackAlignmentTransform` ready for Metal or CPU warping.
    internal static func makeFullResolutionTransform(
        proxyInv: simd_float3x3,
        anchor: AlignmentProxy,
        moving: AlignmentProxy,
        workingWidth: Int,
        workingHeight: Int,
        sourceWidth: Int,
        sourceHeight: Int,
        residual: Float
    ) -> FocusStackAlignmentTransform {
        let gain = estimateExposureGain(moving: moving, anchor: anchor, invTransform: proxyInv)
        let isNearIdentity = isAlmostIdentity(proxyInv)
            && workingWidth == sourceWidth
            && workingHeight == sourceHeight

        if isNearIdentity {
            return FocusStackAlignmentTransform(
                invTransform: matrix_identity_float3x3,
                exposureGain: gain,
                residualScore: residual,
                isIdentity: true
            )
        }

        // H_full = S_src * H_proxy * S_dst^-1
        let sxDst = Float(workingWidth) / Float(max(anchor.width, 1))
        let syDst = Float(workingHeight) / Float(max(anchor.height, 1))
        let sxSrc = Float(sourceWidth) / Float(max(moving.width, 1))
        let sySrc = Float(sourceHeight) / Float(max(moving.height, 1))

        let invSDst = simd_float3x3(columns: (
            SIMD3<Float>(1.0 / sxDst, 0, 0),
            SIMD3<Float>(0, 1.0 / syDst, 0),
            SIMD3<Float>(0, 0, 1)
        ))
        let sSrc = simd_float3x3(columns: (
            SIMD3<Float>(sxSrc, 0, 0),
            SIMD3<Float>(0, sySrc, 0),
            SIMD3<Float>(0, 0, 1)
        ))

        let fullInv = sSrc * proxyInv * invSDst
        return FocusStackAlignmentTransform(
            invTransform: fullInv,
            exposureGain: gain,
            residualScore: residual,
            isIdentity: false
        )
    }

    // MARK: - Vision Registration Helpers

    private static func visionTranslationInverse(
        moving: AlignmentProxy,
        reference: AlignmentProxy
    ) -> simd_float3x3? {
        let request = VNTranslationalImageRegistrationRequest(targetedCGImage: moving.cgImage)
        let handler = VNImageRequestHandler(cgImage: reference.cgImage, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return nil
        }
        guard let obs = request.results?.first as? VNImageTranslationAlignmentObservation else {
            return nil
        }
        // Vision reports bottom-left translation aligning floating -> reference.
        // Convert to top-left inverse mapping (anchor -> moving): negate tx, keep ty sign flipped.
        let tx = Float(obs.alignmentTransform.tx)
        let ty = Float(obs.alignmentTransform.ty)

        // Check both sign conventions against actual pixel residual to be 100% invariant to Vision orientation.
        let candA = translationMatrix(tx: -tx, ty: ty)
        let candB = translationMatrix(tx: tx, ty: -ty)
        let candC = translationMatrix(tx: -tx, ty: -ty)
        let candD = translationMatrix(tx: tx, ty: ty)
        let candidates = [candA, candB, candC, candD]

        var best = candA
        var bestErr = Float.greatestFiniteMagnitude
        for c in candidates {
            let err = evaluateRobustResidual(moving: moving, reference: reference, invTransform: c)
            if err < bestErr {
                bestErr = err
                best = c
            }
        }
        return best
    }

    private static func visionHomographyInverse(
        moving: AlignmentProxy,
        reference: AlignmentProxy
    ) -> simd_float3x3? {
        let request = VNHomographicImageRegistrationRequest(targetedCGImage: moving.cgImage)
        let handler = VNImageRequestHandler(cgImage: reference.cgImage, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return nil
        }
        guard let obs = request.results?.first as? VNImageHomographicAlignmentObservation else {
            return nil
        }

        let warp = obs.warpTransform
        // Convert bottom-left pixel coordinates <-> top-left pixel coordinates via Y-flip conjugation:
        // y_bl = (H - 1) - y_tl.
        let hMinus1 = Float(reference.height - 1)
        let flipY = simd_float3x3(columns: (
            SIMD3<Float>(1, 0, 0),
            SIMD3<Float>(0, -1, 0),
            SIMD3<Float>(0, hMinus1, 1)
        ))
        let topLeftWarp = flipY * warp * flipY

        // Evaluate both direct and inverted directions so we always select the true anchor -> moving inverse.
        var candidates: [simd_float3x3] = [topLeftWarp]
        if abs(simd_determinant(topLeftWarp)) > 1e-6 {
            candidates.append(topLeftWarp.inverse)
        }

        var best: simd_float3x3?
        var bestErr = Float.greatestFiniteMagnitude
        for c in candidates {
            // Normalize so m[2][2] == 1
            let m22 = c.columns.2.z
            guard abs(m22) > 1e-6 else { continue }
            let normC = c * (1.0 / m22)
            guard isGeometricallyPlausible(normC, width: reference.width, height: reference.height) else {
                continue
            }
            let err = evaluateRobustResidual(moving: moving, reference: reference, invTransform: normC)
            if err < bestErr {
                bestErr = err
                best = normC
            }
        }
        return best
    }

    // MARK: - Multi-Scale 4-DOF Similarity Gauss-Newton Optimizer (Translation + Focus-Breathing Scale + Rotation)

    private struct GrayLevel {
        let width: Int
        let height: Int
        let pixels: [Float]
    }

    private static func buildGrayPyramid(_ pixels: [Float], width: Int, height: Int) -> [GrayLevel] {
        var levels: [GrayLevel] = [GrayLevel(width: width, height: height, pixels: pixels)]
        var curr = pixels
        var w = width
        var h = height
        while levels.count < 4 && min(w, h) >= 64 {
            let nw = max(1, w / 2)
            let nh = max(1, h / 2)
            var next = [Float](repeating: 0, count: nw * nh)
            for y in 0..<nh {
                let sy0 = min(h - 1, y * 2)
                let sy1 = min(h - 1, sy0 + 1)
                let row0 = sy0 * w
                let row1 = sy1 * w
                for x in 0..<nw {
                    let sx0 = min(w - 1, x * 2)
                    let sx1 = min(w - 1, sx0 + 1)
                    next[y * nw + x] = 0.25 * (curr[row0 + sx0] + curr[row0 + sx1] + curr[row1 + sx0] + curr[row1 + sx1])
                }
            }
            levels.append(GrayLevel(width: nw, height: nh, pixels: next))
            curr = next
            w = nw
            h = nh
        }
        return levels
    }

    private static func refineSimilarityPyramid(
        moving: AlignmentProxy,
        reference: AlignmentProxy,
        seedInv: simd_float3x3
    ) -> simd_float3x3 {
        let refPyr = buildGrayPyramid(reference.luma, width: reference.width, height: reference.height)
        let movPyr = buildGrayPyramid(moving.luma, width: moving.width, height: moving.height)
        let numLevels = min(refPyr.count, movPyr.count)
        guard numLevels > 0 else { return seedInv }

        // Extract initial similarity parameters (a, b, tx, ty) centered at reference center:
        // x' = cx + a*(x - cx) - b*(y - cy) + tx
        // y' = cy + b*(x - cx) + a*(y - cy) + ty
        let fullCX = Float(reference.width) * 0.5
        let fullCY = Float(reference.height) * 0.5
        let m = seedInv
        var a = 0.5 * (m.columns.0.x + m.columns.1.y)
        var b = 0.5 * (m.columns.0.y - m.columns.1.x)
        let centerMapped = m * SIMD3<Float>(fullCX, fullCY, 1.0)
        let invZ = abs(centerMapped.z) > 1e-6 ? (1.0 / centerMapped.z) : 1.0
        var txFull = centerMapped.x * invZ - fullCX
        var tyFull = centerMapped.y * invZ - fullCY

        // Clamp seed parameters to plausible physical bounds
        let scale0 = hypot(a, b)
        if !scale0.isFinite || scale0 < 0.85 || scale0 > 1.18 {
            a = 1.0
            b = 0.0
            txFull = 0.0
            tyFull = 0.0
        }

        // Coarse-to-fine Gauss-Newton IRLS with Huber weighting
        for levelIdx in stride(from: numLevels - 1, through: 0, by: -1) {
            let refLvl = refPyr[levelIdx]
            let movLvl = movPyr[levelIdx]
            let scaleRatioX = Float(refLvl.width) / Float(reference.width)
            let scaleRatioY = Float(refLvl.height) / Float(reference.height)
            let cx = Float(refLvl.width) * 0.5
            let cy = Float(refLvl.height) * 0.5
            var tx = txFull * scaleRatioX
            var ty = tyFull * scaleRatioY

            let w = refLvl.width
            let h = refLvl.height
            let movW = movLvl.width
            let movH = movLvl.height
            let margin = max(4, min(w, h) / 16)
            let strideStep = levelIdx == 0 ? 2 : 1
            let maxIter = levelIdx == 0 ? 8 : 10
            let huberDelta: Float = 0.06

            // Normalize brightness locally for illumination-invariant gradient alignment
            let refMean = meanLuma(refLvl.pixels)
            let movMean = meanLuma(movLvl.pixels)
            let lumScale = max(0.7, min(1.4, refMean / max(movMean, 1e-3)))

            for _ in 0..<maxIter {
                // 4x4 normal matrix H and RHS vector g for delta = [da, db, dtx, dty]
                var hMat = [Double](repeating: 0, count: 16)
                var gVec = [Double](repeating: 0, count: 4)
                var sampleCount = 0

                var y = margin
                while y < h - margin {
                    let dy = Float(y) - cy
                    let rowOff = y * w
                    var x = margin
                    while x < w - margin {
                        let dx = Float(x) - cx
                        let sx = cx + a * dx - b * dy + tx
                        let sy = cy + b * dx + a * dy + ty

                        if sx >= 1.5 && sx <= Float(movW - 2) - 0.5 && sy >= 1.5 && sy <= Float(movH - 2) - 0.5 {
                            let valM = bilinearSample(movLvl.pixels, width: movW, height: movH, x: sx, y: sy) * lumScale
                            let gxM = 0.5 * (
                                bilinearSample(movLvl.pixels, width: movW, height: movH, x: sx + 1.0, y: sy)
                                - bilinearSample(movLvl.pixels, width: movW, height: movH, x: sx - 1.0, y: sy)
                            ) * lumScale
                            let gyM = 0.5 * (
                                bilinearSample(movLvl.pixels, width: movW, height: movH, x: sx, y: sy + 1.0)
                                - bilinearSample(movLvl.pixels, width: movW, height: movH, x: sx, y: sy - 1.0)
                            ) * lumScale

                            let gradSq = gxM * gxM + gyM * gyM
                            if gradSq > 1e-5 {
                                let err = refLvl.pixels[rowOff + x] - valM
                                let absErr = abs(err)
                                let weight = Double(absErr <= huberDelta ? 1.0 : (huberDelta / absErr))

                                // Jacobian of M(x'(p), y'(p)) w.r.t. [a, b, tx, ty]
                                // dx'/da = dx,  dy'/da = dy
                                // dx'/db = -dy, dy'/db = dx
                                // dx'/dtx = 1,  dy'/dtx = 0
                                // dx'/dty = 0,  dy'/dty = 1
                                let j0 = Double(gxM * dx + gyM * dy)
                                let j1 = Double(-gxM * dy + gyM * dx)
                                let j2 = Double(gxM)
                                let j3 = Double(gyM)
                                let r = Double(err)

                                let j = (j0, j1, j2, j3)
                                hMat[0]  += weight * j.0 * j.0
                                hMat[1]  += weight * j.0 * j.1
                                hMat[2]  += weight * j.0 * j.2
                                hMat[3]  += weight * j.0 * j.3
                                hMat[5]  += weight * j.1 * j.1
                                hMat[6]  += weight * j.1 * j.2
                                hMat[7]  += weight * j.1 * j.3
                                hMat[10] += weight * j.2 * j.2
                                hMat[11] += weight * j.2 * j.3
                                hMat[15] += weight * j.3 * j.3

                                gVec[0] += weight * j.0 * r
                                gVec[1] += weight * j.1 * r
                                gVec[2] += weight * j.2 * r
                                gVec[3] += weight * j.3 * r
                                sampleCount += 1
                            }
                        }
                        x += strideStep
                    }
                    y += strideStep
                }

                guard sampleCount >= 32 else { break }

                // Symmetrize and add tiny Levenberg-Marquardt damping
                hMat[4] = hMat[1]
                hMat[8] = hMat[2]
                hMat[9] = hMat[6]
                hMat[12] = hMat[3]
                hMat[13] = hMat[7]
                hMat[14] = hMat[11]

                hMat[0]  += 1e-3 * max(1.0, hMat[0] * 1e-3)
                hMat[5]  += 1e-3 * max(1.0, hMat[5] * 1e-3)
                hMat[10] += 1e-3 * max(1.0, hMat[10] * 1e-3)
                hMat[15] += 1e-3 * max(1.0, hMat[15] * 1e-3)

                guard let step = solve4x4(hMat, gVec) else { break }

                // Clamp individual step to avoid overshoot
                let da = Float(max(-0.04, min(0.04, step[0])))
                let db = Float(max(-0.04, min(0.04, step[1])))
                let dtx = Float(max(-8.0, min(8.0, step[2])))
                let dty = Float(max(-8.0, min(8.0, step[3])))

                a += da
                b += db
                tx += dtx
                ty += dty

                if abs(dtx) < 0.02 && abs(dty) < 0.02 && abs(da) < 1e-4 && abs(db) < 1e-4 {
                    break
                }
            }

            txFull = tx / max(scaleRatioX, 1e-6)
            tyFull = ty / max(scaleRatioY, 1e-6)
        }

        // Convert centered similarity (a, b, txFull, tyFull) back to homogeneous 3x3 matrix:
        // x' = a*x - b*y + (fullCX - a*fullCX + b*fullCY + txFull)
        // y' = b*x + a*y + (fullCY - b*fullCX - a*fullCY + tyFull)
        let m02 = fullCX - a * fullCX + b * fullCY + txFull
        let m12 = fullCY - b * fullCX - a * fullCY + tyFull
        return simd_float3x3(columns: (
            SIMD3<Float>(a, b, 0),
            SIMD3<Float>(-b, a, 0),
            SIMD3<Float>(m02, m12, 1)
        ))
    }

    // MARK: - Photometric Evaluation & Sanity Bounds

    internal static func evaluateRobustResidual(
        moving: AlignmentProxy,
        reference: AlignmentProxy,
        invTransform: simd_float3x3
    ) -> Float {
        let w = reference.width
        let h = reference.height
        let movW = moving.width
        let movH = moving.height
        let marginX = max(4, w / 12)
        let marginY = max(4, h / 12)
        let step = max(1, min(w, h) / 96)

        let refMean = meanLuma(reference.luma)
        let movMean = meanLuma(moving.luma)
        let lumScale = max(0.7, min(1.4, refMean / max(movMean, 1e-3)))

        var totalErr: Double = 0
        var count = 0
        var y = marginY
        while y < h - marginY {
            let rowOff = y * w
            var x = marginX
            while x < w - marginX {
                let p = invTransform * SIMD3<Float>(Float(x), Float(y), 1.0)
                guard abs(p.z) > 1e-5 else {
                    x += step
                    continue
                }
                let sx = p.x / p.z
                let sy = p.y / p.z
                if sx >= 0 && sx <= Float(movW - 1) && sy >= 0 && sy <= Float(movH - 1) {
                    let mv = bilinearSample(moving.luma, width: movW, height: movH, x: sx, y: sy) * lumScale
                    let diff = abs(reference.luma[rowOff + x] - mv)
                    // Truncated L1 (robust to local out-of-focus differences)
                    totalErr += Double(min(diff, 0.25))
                    count += 1
                }
                x += step
            }
            y += step
        }

        // Penalize warps that lose > 35% of overlap area
        let expectedSamples = max(1, ((w - 2 * marginX) / step) * ((h - 2 * marginY) / step))
        if count < (expectedSamples * 65) / 100 {
            return 1.0
        }
        return Float(totalErr / Double(max(count, 1)))
    }

    internal static func estimateExposureGain(
        moving: AlignmentProxy,
        anchor: AlignmentProxy,
        invTransform: simd_float3x3
    ) -> Float {
        let w = anchor.width
        let h = anchor.height
        let movW = moving.width
        let movH = moving.height
        let step = max(1, min(w, h) / 64)
        var sumAnchor: Double = 0
        var sumMoving: Double = 0
        var count = 0

        var y = 0
        while y < h {
            let rowOff = y * w
            var x = 0
            while x < w {
                let p = invTransform * SIMD3<Float>(Float(x), Float(y), 1.0)
                if abs(p.z) > 1e-5 {
                    let sx = p.x / p.z
                    let sy = p.y / p.z
                    if sx >= 1 && sx <= Float(movW - 2) && sy >= 1 && sy <= Float(movH - 2) {
                        let aVal = anchor.luma[rowOff + x]
                        let mVal = bilinearSample(moving.luma, width: movW, height: movH, x: sx, y: sy)
                        // Ignore clipped highlights and crushed shadows when matching exposure
                        if aVal > 0.03 && aVal < 0.95 && mVal > 0.03 && mVal < 0.95 {
                            sumAnchor += Double(aVal)
                            sumMoving += Double(mVal)
                            count += 1
                        }
                    }
                }
                x += step
            }
            y += step
        }

        guard count >= 64, sumMoving > 1e-3 else { return 1.0 }
        let ratio = Float(sumAnchor / sumMoving)
        // If exposure difference is tiny (< 0.8%), keep exact 1.0 to avoid unnecessary quantization
        if abs(ratio - 1.0) < 0.008 {
            return 1.0
        }
        return max(0.75, min(1.33, ratio))
    }

    internal static func isGeometricallyPlausible(_ m: simd_float3x3, width: Int, height: Int) -> Bool {
        let w = Float(width)
        let h = Float(height)
        let maxShift = max(w, h) * 0.18

        // Check all entries finite
        for c in 0..<3 {
            let col = m[c]
            if !col.x.isFinite || !col.y.isFinite || !col.z.isFinite {
                return false
            }
        }

        // Check mapped corners stay within reasonable shift and preserve positive orientation
        let corners = [
            SIMD3<Float>(0, 0, 1),
            SIMD3<Float>(w - 1, 0, 1),
            SIMD3<Float>(w - 1, h - 1, 1),
            SIMD3<Float>(0, h - 1, 1)
        ]
        var mapped: [SIMD2<Float>] = []
        mapped.reserveCapacity(4)

        for corner in corners {
            let p = m * corner
            guard p.z > 0.25 && p.z < 4.0 else { return false }
            let pt = SIMD2<Float>(p.x / p.z, p.y / p.z)
            let orig = SIMD2<Float>(corner.x, corner.y)
            if simd_distance(pt, orig) > maxShift {
                return false
            }
            mapped.append(pt)
        }

        // Check horizontal and vertical scale ratios are within focus-breathing bounds [0.84, 1.18]
        let topLen = simd_distance(mapped[0], mapped[1])
        let botLen = simd_distance(mapped[3], mapped[2])
        let leftLen = simd_distance(mapped[0], mapped[3])
        let rightLen = simd_distance(mapped[1], mapped[2])
        let sx1 = topLen / max(w - 1, 1)
        let sx2 = botLen / max(w - 1, 1)
        let sy1 = leftLen / max(h - 1, 1)
        let sy2 = rightLen / max(h - 1, 1)

        for s in [sx1, sx2, sy1, sy2] {
            if s < 0.84 || s > 1.18 { return false }
        }

        // Reject severe anisotropic distortion or perspective skew
        let aspectRatio = max(sx1, sx2) / max(min(sy1, sy2), 1e-4)
        if aspectRatio > 1.12 || aspectRatio < 0.89 {
            return false
        }

        // Ensure positive Jacobian area (no reflection/inversion)
        let e1 = mapped[1] - mapped[0]
        let e2 = mapped[3] - mapped[0]
        let cross = e1.x * e2.y - e1.y * e2.x
        return cross > 0
    }

    private static func isAlmostIdentity(_ m: simd_float3x3) -> Bool {
        let id = matrix_identity_float3x3
        var maxDiff: Float = 0
        for c in 0..<3 {
            let d = simd_abs(m[c] - id[c])
            maxDiff = max(maxDiff, max(d.x, max(d.y, d.z)))
        }
        return maxDiff < 1e-4
    }

    private static func translationMatrix(tx: Float, ty: Float) -> simd_float3x3 {
        simd_float3x3(columns: (
            SIMD3<Float>(1, 0, 0),
            SIMD3<Float>(0, 1, 0),
            SIMD3<Float>(tx, ty, 1)
        ))
    }

    private static func meanLuma(_ pixels: [Float]) -> Float {
        guard !pixels.isEmpty else { return 0.5 }
        var mean: Float = 0
        vDSP_meanv(pixels, 1, &mean, vDSP_Length(pixels.count))
        return mean
    }

    private static func bilinearSample(
        _ pixels: [Float],
        width: Int,
        height: Int,
        x: Float,
        y: Float
    ) -> Float {
        let clampedX = max(0, min(Float(width - 1), x))
        let clampedY = max(0, min(Float(height - 1), y))
        let x0 = Int(clampedX)
        let y0 = Int(clampedY)
        let x1 = min(width - 1, x0 + 1)
        let y1 = min(height - 1, y0 + 1)
        let fx = clampedX - Float(x0)
        let fy = clampedY - Float(y0)

        let row0 = y0 * width
        let row1 = y1 * width
        let v00 = pixels[row0 + x0]
        let v10 = pixels[row0 + x1]
        let v01 = pixels[row1 + x0]
        let v11 = pixels[row1 + x1]

        let top = v00 + fx * (v10 - v00)
        let bot = v01 + fx * (v11 - v01)
        return top + fy * (bot - top)
    }

    /// Solves a `4 × 4` dense linear system `A x = b` via Gaussian elimination with partial pivoting.
    private static func solve4x4(_ aIn: [Double], _ bIn: [Double]) -> [Double]? {
        var a = aIn
        var b = bIn
        let n = 4

        for col in 0..<n {
            var pivotRow = col
            var maxAbs = abs(a[col * n + col])
            for row in (col + 1)..<n {
                let v = abs(a[row * n + col])
                if v > maxAbs {
                    maxAbs = v
                    pivotRow = row
                }
            }
            guard maxAbs > 1e-12 else { return nil }

            if pivotRow != col {
                for k in col..<n {
                    a.swapAt(col * n + k, pivotRow * n + k)
                }
                b.swapAt(col, pivotRow)
            }

            let diag = a[col * n + col]
            for row in (col + 1)..<n {
                let factor = a[row * n + col] / diag
                for k in col..<n {
                    a[row * n + k] -= factor * a[col * n + k]
                }
                b[row] -= factor * b[col]
            }
        }

        var x = [Double](repeating: 0, count: n)
        for row in stride(from: n - 1, through: 0, by: -1) {
            var sum = b[row]
            for k in (row + 1)..<n {
                sum -= a[row * n + k] * x[k]
            }
            x[row] = sum / a[row * n + row]
            if !x[row].isFinite { return nil }
        }
        return x
    }
}
