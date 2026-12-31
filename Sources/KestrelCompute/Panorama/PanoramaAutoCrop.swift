import CoreGraphics
import Foundation
import simd

/// Computes the largest clean axis-aligned inscribed interior rectangle inside a warped panorama's
/// binary validity mask, eliminating black warp borders in `O(width * height)` time.
internal enum PanoramaAutoCropper {
    /// Finds the maximum-area rectangle consisting exclusively of valid (`non-zero`) pixels.
    ///
    /// Uses a monotonic-stack largest-rectangle-in-histogram sweep across every row of the
    /// coverage mask, optionally applying a tiny safety inset to clip bilinear edge fringes.
    ///
    /// Args:
    ///   coverageMask: Row-major byte mask (`width * height` elements; non-zero = valid pixel).
    ///   width: Mask width in pixels.
    ///   height: Mask height in pixels.
    ///   safetyInset: Optional border inset in pixels (default `1`) applied when interior size permits.
    ///
    /// Returns:
    ///   An integer-aligned `CGRect` free of empty border pixels, or the full canvas rect if degenerate.
    static func largestInscribedRectangle(
        coverageMask: [UInt8],
        width: Int,
        height: Int,
        safetyInset: Int = 1
    ) -> CGRect {
        let fullRect = CGRect(x: 0, y: 0, width: max(1, width), height: max(1, height))
        guard width > 0, height > 0, coverageMask.count >= width * height else {
            return fullRect
        }

        var heights = [Int](repeating: 0, count: width + 1) // sentinel 0 at index `width`
        var stack = [Int]()
        stack.reserveCapacity(width + 1)

        var bestArea = 0
        var bestX = 0
        var bestY = 0
        var bestW = 0
        var bestH = 0

        coverageMask.withUnsafeBufferPointer { maskPtr in
            heights.withUnsafeMutableBufferPointer { hPtr in
                for y in 0..<height {
                    let rowOffset = y * width
                    for x in 0..<width {
                        if maskPtr[rowOffset + x] != 0 {
                            hPtr[x] += 1
                        } else {
                            hPtr[x] = 0
                        }
                    }
                    hPtr[width] = 0

                    stack.removeAll(keepingCapacity: true)
                    for x in 0...width {
                        let currentH = hPtr[x]
                        while let topIndex = stack.last, hPtr[topIndex] > currentH {
                            stack.removeLast()
                            let rectH = hPtr[topIndex]
                            let leftEdge = stack.last.map { $0 + 1 } ?? 0
                            let rectW = x - leftEdge
                            let area = rectW * rectH
                            if area > bestArea {
                                bestArea = area
                                bestX = leftEdge
                                bestY = y - rectH + 1
                                bestW = rectW
                                bestH = rectH
                            }
                        }
                        stack.append(x)
                    }
                }
            }
        }

        guard bestArea > 0, bestW > 0, bestH > 0 else {
            return fullRect
        }

        let inset = max(0, safetyInset)
        if inset > 0 && bestW > inset * 2 + 8 && bestH > inset * 2 + 8 {
            return CGRect(
                x: bestX + inset,
                y: bestY + inset,
                width: bestW - inset * 2,
                height: bestH - inset * 2
            )
        }

        return CGRect(x: bestX, y: bestY, width: bestW, height: bestH)
    }
}

/// Invertible smooth boundary-envelope warp field pulling irregular curved panorama borders
/// outward toward the bounding rectangle proportionally to `amount ∈ [0, 1]`.
///
/// Provides exact closed-form `inverseMap` (for resampling pixels) and `forwardMap`
/// (for transforming alignment features, seams, and frame footprints into warped space).
internal struct PanoramaBoundaryWarpField: Sendable {
    let width: Int
    let height: Int
    /// Warp strength in `[0.0, 1.0]` (`0.0` = identity, `1.0` = full bounding rectangle).
    let amount: Double
    /// Smooth valid interior top/bottom envelope per column (`width` entries).
    let topEnv: [Double]
    let bottomEnv: [Double]
    /// Smooth valid interior left/right envelope per row (`height` entries).
    let leftEnv: [Double]
    let rightEnv: [Double]

    /// Maps an output warped coordinate `(dstX, dstY)` back to pre-warp canvas coordinate `(srcX, srcY)`.
    ///
    /// Args:
    ///   dstX: Warped X coordinate in `[0, width - 1]`.
    ///   dstY: Warped Y coordinate in `[0, height - 1]`.
    ///
    /// Returns:
    ///   Corresponding unwarped canvas coordinate `(srcX, srcY)`.
    @inline(__always)
    func inverseMap(dstX: Double, dstY: Double) -> SIMD2<Double> {
        guard amount > 1e-4, width > 1, height > 1 else {
            return SIMD2<Double>(dstX, dstY)
        }
        let maxW = Double(width - 1)
        let maxH = Double(height - 1)

        let lX = Self.sample1D(leftEnv, at: dstY)
        let rX = Self.sample1D(rightEnv, at: dstY)
        let u = max(0.0, min(1.0, dstX / maxW))
        let fullSrcX = lX + u * (rX - lX)
        let srcX = dstX + amount * (fullSrcX - dstX)

        let tY = Self.sample1D(topEnv, at: srcX)
        let bY = Self.sample1D(bottomEnv, at: srcX)
        let v = max(0.0, min(1.0, dstY / maxH))
        let fullSrcY = tY + v * (bY - tY)
        let srcY = dstY + amount * (fullSrcY - dstY)

        return SIMD2<Double>(srcX, srcY)
    }

    /// Maps a pre-warp panorama canvas coordinate `(srcX, srcY)` forward into warped coordinate `(dstX, dstY)`.
    ///
    /// Exact closed-form algebraic inverse of `inverseMap(dstX:dstY:)`.
    ///
    /// Args:
    ///   srcX: Pre-warp canvas X coordinate.
    ///   srcY: Pre-warp canvas Y coordinate.
    ///
    /// Returns:
    ///   Corresponding warped canvas coordinate `(dstX, dstY)`.
    @inline(__always)
    func forwardMap(srcX: Double, srcY: Double) -> SIMD2<Double> {
        guard amount > 1e-4, width > 1, height > 1 else {
            return SIMD2<Double>(srcX, srcY)
        }
        let maxW = Double(width - 1)
        let maxH = Double(height - 1)

        let tY = Self.sample1D(topEnv, at: srcX)
        let bY = Self.sample1D(bottomEnv, at: srcX)
        let denomY = max(1e-4, (1.0 - amount) + amount * ((bY - tY) / maxH))
        let dstY = (srcY - amount * tY) / denomY

        let lX = Self.sample1D(leftEnv, at: dstY)
        let rX = Self.sample1D(rightEnv, at: dstY)
        let denomX = max(1e-4, (1.0 - amount) + amount * ((rX - lX) / maxW))
        let dstX = (srcX - amount * lX) / denomX

        return SIMD2<Double>(dstX, dstY)
    }

    @inline(__always)
    private static func sample1D(_ table: [Double], at x: Double) -> Double {
        let n = table.count
        guard n > 0 else { return 0.0 }
        if x <= 0.0 { return table[0] }
        let last = Double(n - 1)
        if x >= last { return table[n - 1] }
        let i0 = Int(floor(x))
        let i1 = min(i0 + 1, n - 1)
        let t = x - Double(i0)
        return table[i0] * (1.0 - t) + table[i1] * t
    }
}

/// Content-preserving Boundary Warp engine pulling irregular curved panorama edges outward to
/// fill the bounding rectangle without cropping away sky or foreground detail.
internal enum PanoramaBoundaryWarper {
    private struct SendableReadPtr<T>: @unchecked Sendable {
        let base: UnsafePointer<T>
    }
    private struct SendableWritePtr<T>: @unchecked Sendable {
        let base: UnsafeMutablePointer<T>
    }

    /// Computes a smooth boundary-warp field from `rendered.coverageMask` and resamples the 16-bit
    /// panorama pixels and coverage mask proportionally to `amount ∈ (0.005, 1.0]`.
    ///
    /// Args:
    ///   rendered: 16-bit rendered panorama pixels and binary coverage mask.
    ///   amount: Requested `boundaryWarp` strength in `[0.0, 1.0]`.
    ///
    /// Returns:
    ///   Tuple `(warpedOutput, warpField)` containing the boundary-warped 16-bit output and its
    ///   exact bidirectional `PanoramaBoundaryWarpField` (or `nil` field if no warping was needed).
    static func apply(
        to rendered: PanoramaRenderedOutput,
        amount rawAmount: Double
    ) -> (output: PanoramaRenderedOutput, field: PanoramaBoundaryWarpField?) {
        let amount = min(1.0, max(0.0, rawAmount))
        let w = rendered.width
        let h = rendered.height
        guard amount > 0.005, w >= 16, h >= 16, rendered.coverageMask.count >= w * h else {
            return (rendered, nil)
        }

        // 1. Measure raw valid horizontal spans [leftRaw[y], rightRaw[y]] and vertical spans [topRaw[x], botRaw[x]].
        var topRaw = [Double](repeating: -1.0, count: w)
        var botRaw = [Double](repeating: -1.0, count: w)
        var leftRaw = [Double](repeating: -1.0, count: h)
        var rightRaw = [Double](repeating: -1.0, count: h)

        var anyInvalid = false
        rendered.coverageMask.withUnsafeBufferPointer { mask in
            for y in 0..<h {
                let row = y * w
                var firstX = -1
                var lastX = -1
                for x in 0..<w {
                    if mask[row + x] != 0 {
                        if firstX < 0 { firstX = x }
                        lastX = x
                        if topRaw[x] < 0 { topRaw[x] = Double(y) }
                        botRaw[x] = Double(y)
                    } else {
                        anyInvalid = true
                    }
                }
                if firstX >= 0 {
                    leftRaw[y] = Double(firstX)
                    rightRaw[y] = Double(lastX)
                }
            }
        }

        // If every pixel is already covered, no boundary warp is needed.
        guard anyInvalid else {
            return (rendered, nil)
        }

        // 2. Fill any empty outer rows/columns from nearest valid interior neighbor.
        fillMissingEnvelope(&topRaw, defaultValue: 0.0)
        fillMissingEnvelope(&botRaw, defaultValue: Double(h - 1))
        fillMissingEnvelope(&leftRaw, defaultValue: 0.0)
        fillMissingEnvelope(&rightRaw, defaultValue: Double(w - 1))

        // 3. Smooth envelopes gently while guaranteeing they stay strictly inside valid pixels
        //    so `boundaryWarp == 1.0` eliminates empty black corners without jagged vertical tearing.
        let radiusX = max(4, min(48, w / 48))
        let radiusY = max(4, min(48, h / 48))

        let topSmoothed = smoothEnvelope(topRaw, radius: radiusX)
        let botSmoothed = smoothEnvelope(botRaw, radius: radiusX)
        let leftSmoothed = smoothEnvelope(leftRaw, radius: radiusY)
        let rightSmoothed = smoothEnvelope(rightRaw, radius: radiusY)

        var topEnv = [Double](repeating: 0, count: w)
        var botEnv = [Double](repeating: Double(h - 1), count: w)
        for x in 0..<w {
            let t = max(topSmoothed[x], topRaw[x] + 1.0)
            let b = min(botSmoothed[x], botRaw[x] - 1.0)
            if b - t >= 4.0 {
                topEnv[x] = max(0.0, min(Double(h - 5), t))
                botEnv[x] = max(topEnv[x] + 4.0, min(Double(h - 1), b))
            } else {
                let mid = max(2.0, min(Double(h - 3), 0.5 * (topRaw[x] + botRaw[x])))
                topEnv[x] = mid - 2.0
                botEnv[x] = mid + 2.0
            }
        }

        var leftEnv = [Double](repeating: 0, count: h)
        var rightEnv = [Double](repeating: Double(w - 1), count: h)
        for y in 0..<h {
            let l = max(leftSmoothed[y], leftRaw[y] + 1.0)
            let r = min(rightSmoothed[y], rightRaw[y] - 1.0)
            if r - l >= 4.0 {
                leftEnv[y] = max(0.0, min(Double(w - 5), l))
                rightEnv[y] = max(leftEnv[y] + 4.0, min(Double(w - 1), r))
            } else {
                let mid = max(2.0, min(Double(w - 3), 0.5 * (leftRaw[y] + rightRaw[y])))
                leftEnv[y] = mid - 2.0
                rightEnv[y] = mid + 2.0
            }
        }

        let field = PanoramaBoundaryWarpField(
            width: w,
            height: h,
            amount: amount,
            topEnv: topEnv,
            bottomEnv: botEnv,
            leftEnv: leftEnv,
            rightEnv: rightEnv
        )

        // 4. Parallel bilinear 16-bit resampling across rows.
        var dstRGBA16 = [UInt16](repeating: 0, count: w * h * 4)
        var dstMask = [UInt8](repeating: 0, count: w * h)

        rendered.rgba16.withUnsafeBufferPointer { srcPxBuf in
            rendered.coverageMask.withUnsafeBufferPointer { srcMaskBuf in
                dstRGBA16.withUnsafeMutableBufferPointer { dstPxBuf in
                    dstMask.withUnsafeMutableBufferPointer { dstMaskBuf in
                        guard let srcPxBase = srcPxBuf.baseAddress,
                              let srcMaskBase = srcMaskBuf.baseAddress,
                              let dstPxBase = dstPxBuf.baseAddress,
                              let dstMaskBase = dstMaskBuf.baseAddress else { return }

                        let sPx = SendableReadPtr(base: srcPxBase)
                        let sMask = SendableReadPtr(base: srcMaskBase)
                        let dPx = SendableWritePtr(base: dstPxBase)
                        let dMask = SendableWritePtr(base: dstMaskBase)

                        DispatchQueue.concurrentPerform(iterations: h) { y in
                            let dstY = Double(y)
                            let rowOff = y * w
                            let srcPtr = sPx.base
                            let srcMPtr = sMask.base
                            let dstPtr = dPx.base
                            let dstMPtr = dMask.base

                            for x in 0..<w {
                                let srcPt = field.inverseMap(dstX: Double(x), dstY: dstY)
                                let sx = max(0.0, min(Double(w - 1), srcPt.x))
                                let sy = max(0.0, min(Double(h - 1), srcPt.y))

                                let x0 = Int(floor(sx))
                                let y0 = Int(floor(sy))
                                let x1 = min(x0 + 1, w - 1)
                                let y1 = min(y0 + 1, h - 1)
                                let fx = sx - Double(x0)
                                let fy = sy - Double(y0)

                                let m00 = srcMPtr[y0 * w + x0] != 0
                                let m10 = srcMPtr[y0 * w + x1] != 0
                                let m01 = srcMPtr[y1 * w + x0] != 0
                                let m11 = srcMPtr[y1 * w + x1] != 0

                                guard m00 || m10 || m01 || m11 else { continue }

                                let w00 = m00 ? (1.0 - fx) * (1.0 - fy) : 0.0
                                let w10 = m10 ? fx * (1.0 - fy) : 0.0
                                let w01 = m01 ? (1.0 - fx) * fy : 0.0
                                let w11 = m11 ? fx * fy : 0.0
                                let wSum = w00 + w10 + w01 + w11
                                guard wSum > 0.25 else { continue }

                                let invW = 1.0 / wSum
                                let i00 = (y0 * w + x0) * 4
                                let i10 = (y0 * w + x1) * 4
                                let i01 = (y1 * w + x0) * 4
                                let i11 = (y1 * w + x1) * 4

                                let r = (Double(srcPtr[i00]) * w00 + Double(srcPtr[i10]) * w10
                                    + Double(srcPtr[i01]) * w01 + Double(srcPtr[i11]) * w11) * invW
                                let g = (Double(srcPtr[i00 + 1]) * w00 + Double(srcPtr[i10 + 1]) * w10
                                    + Double(srcPtr[i01 + 1]) * w01 + Double(srcPtr[i11 + 1]) * w11) * invW
                                let b = (Double(srcPtr[i00 + 2]) * w00 + Double(srcPtr[i10 + 2]) * w10
                                    + Double(srcPtr[i01 + 2]) * w01 + Double(srcPtr[i11 + 2]) * w11) * invW

                                let outBase = (rowOff + x) * 4
                                dstPtr[outBase + 0] = UInt16(max(0.0, min(65535.0, r.rounded())))
                                dstPtr[outBase + 1] = UInt16(max(0.0, min(65535.0, g.rounded())))
                                dstPtr[outBase + 2] = UInt16(max(0.0, min(65535.0, b.rounded())))
                                dstPtr[outBase + 3] = 65535
                                dstMPtr[rowOff + x] = (m00 && m10 && m01 && m11) ? 1 : (wSum > 0.65 ? 1 : 0)
                            }
                        }
                    }
                }
            }
        }

        let warped = PanoramaRenderedOutput(
            rgba16: dstRGBA16,
            coverageMask: dstMask,
            width: w,
            height: h
        )
        return (warped, field)
    }

    private static func fillMissingEnvelope(_ values: inout [Double], defaultValue: Double) {
        let n = values.count
        guard n > 0 else { return }
        var firstValid = -1
        for i in 0..<n where values[i] >= 0 {
            firstValid = i
            break
        }
        guard firstValid >= 0 else {
            for i in 0..<n { values[i] = defaultValue }
            return
        }
        for i in 0..<firstValid {
            values[i] = values[firstValid]
        }
        var lastValid = values[firstValid]
        for i in firstValid..<n {
            if values[i] >= 0 {
                lastValid = values[i]
            } else {
                values[i] = lastValid
            }
        }
    }

    /// Two-pass box filter producing a smooth C1-like boundary envelope in `O(N)`.
    private static func smoothEnvelope(_ values: [Double], radius: Int) -> [Double] {
        let n = values.count
        guard n > 2, radius >= 1 else { return values }

        func boxPass(_ src: [Double]) -> [Double] {
            var prefix = [Double](repeating: 0, count: n + 1)
            for i in 0..<n { prefix[i + 1] = prefix[i] + src[i] }
            var out = [Double](repeating: 0, count: n)
            for i in 0..<n {
                let lo = max(0, i - radius)
                let hi = min(n - 1, i + radius)
                out[i] = (prefix[hi + 1] - prefix[lo]) / Double(hi - lo + 1)
            }
            return out
        }

        return boxPass(boxPass(values))
    }
}
