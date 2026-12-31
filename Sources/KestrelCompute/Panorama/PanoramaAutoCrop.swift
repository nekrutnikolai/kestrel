import CoreGraphics
import Foundation
import simd

/// Summary of valid pixel spans across columns and rows of a stitched panorama coverage mask.
internal struct PanoramaValidSpanMetrics: Sendable {
    /// Representative single-frame vertical height (60th percentile of valid column heights).
    let medianColumnHeight: Double
    /// Mean vertical midpoint across valid columns.
    let meanColumnMidY: Double
    /// Representative horizontal width (60th percentile of valid row widths).
    let medianRowWidth: Double
    /// Mean horizontal midpoint across valid rows.
    let meanRowMidX: Double
    /// Tight axis-aligned bounding box enclosing all non-zero pixels in `coverageMask`.
    let tightBounds: CGRect
}

/// Computes the largest clean axis-aligned inscribed interior rectangle inside a warped panorama's
/// binary validity mask, eliminating black warp borders in `O(width * height)` time while guarding
/// against degenerate razor-thin ribbon crops on multi-frame handheld sweeps.
internal enum PanoramaAutoCropper {
    /// Measures representative single-frame vertical column height, horizontal row width, midpoints,
    /// and tight valid bounding box from `coverageMask` in `O(width * height)`.
    ///
    /// Args:
    ///   coverageMask: Row-major byte mask (`width * height` elements; non-zero = valid pixel).
    ///   width: Mask width in pixels.
    ///   height: Mask height in pixels.
    ///
    /// Returns:
    ///   `PanoramaValidSpanMetrics` describing true single-frame optical thickness and bounds.
    static func medianValidSpans(
        coverageMask: [UInt8],
        width: Int,
        height: Int
    ) -> PanoramaValidSpanMetrics {
        let fullRect = CGRect(x: 0, y: 0, width: max(1, width), height: max(1, height))
        guard width > 0, height > 0, coverageMask.count >= width * height else {
            return PanoramaValidSpanMetrics(
                medianColumnHeight: Double(max(1, height)),
                meanColumnMidY: Double(max(0, height - 1)) * 0.5,
                medianRowWidth: Double(max(1, width)),
                meanRowMidX: Double(max(0, width - 1)) * 0.5,
                tightBounds: fullRect
            )
        }

        var topPerCol = [Int](repeating: -1, count: width)
        var botPerCol = [Int](repeating: -1, count: width)
        var rowWidths: [Double] = []
        rowWidths.reserveCapacity(height)
        var rowMidSum = 0.0
        var validRowCount = 0

        var minX = width
        var maxX = -1
        var minY = height
        var maxY = -1

        coverageMask.withUnsafeBufferPointer { mask in
            for y in 0..<height {
                let rowOff = y * width
                var firstX = -1
                var lastX = -1
                for x in 0..<width where mask[rowOff + x] != 0 {
                    if firstX < 0 { firstX = x }
                    lastX = x
                    if topPerCol[x] < 0 { topPerCol[x] = y }
                    botPerCol[x] = y
                }
                if firstX >= 0 {
                    minX = min(minX, firstX)
                    maxX = max(maxX, lastX)
                    minY = min(minY, y)
                    maxY = max(maxY, y)
                    rowWidths.append(Double(lastX - firstX + 1))
                    rowMidSum += 0.5 * Double(firstX + lastX)
                    validRowCount += 1
                }
            }
        }

        guard maxX >= minX, maxY >= minY else {
            return PanoramaValidSpanMetrics(
                medianColumnHeight: Double(height),
                meanColumnMidY: Double(height - 1) * 0.5,
                medianRowWidth: Double(width),
                meanRowMidX: Double(width - 1) * 0.5,
                tightBounds: fullRect
            )
        }

        var colHeights: [Double] = []
        colHeights.reserveCapacity(maxX - minX + 1)
        var colMidSum = 0.0
        var validColCount = 0
        for x in minX...maxX where topPerCol[x] >= 0 {
            colHeights.append(Double(botPerCol[x] - topPerCol[x] + 1))
            colMidSum += 0.5 * Double(topPerCol[x] + botPerCol[x])
            validColCount += 1
        }

        colHeights.sort()
        rowWidths.sort()

        // Use the 60th percentile so tapered outer warp-corner columns do not bias single-frame height downward.
        let medColH = colHeights.isEmpty
            ? Double(maxY - minY + 1)
            : colHeights[min(colHeights.count - 1, Int((Double(colHeights.count - 1) * 0.60).rounded()))]
        let medRowW = rowWidths.isEmpty
            ? Double(maxX - minX + 1)
            : rowWidths[min(rowWidths.count - 1, Int((Double(rowWidths.count - 1) * 0.60).rounded()))]

        let meanMidY = validColCount > 0 ? (colMidSum / Double(validColCount)) : (0.5 * Double(minY + maxY))
        let meanMidX = validRowCount > 0 ? (rowMidSum / Double(validRowCount)) : (0.5 * Double(minX + maxX))
        let tight = CGRect(
            x: minX,
            y: minY,
            width: max(1, maxX - minX + 1),
            height: max(1, maxY - minY + 1)
        )

        return PanoramaValidSpanMetrics(
            medianColumnHeight: medColH,
            meanColumnMidY: meanMidY,
            medianRowWidth: medRowW,
            meanRowMidX: meanMidX,
            tightBounds: tight
        )
    }

    /// Finds the maximum-area rectangle consisting exclusively of valid (`non-zero`) pixels,
    /// preferring rectangles meeting `minimumHeight` when available so wide sweeps never collapse
    /// into razor-thin horizontal ribbons.
    ///
    /// Uses a monotonic-stack largest-rectangle-in-histogram sweep across every row of the
    /// coverage mask, optionally applying a tiny safety inset to clip bilinear edge fringes.
    ///
    /// Args:
    ///   coverageMask: Row-major byte mask (`width * height` elements; non-zero = valid pixel).
    ///   width: Mask width in pixels.
    ///   height: Mask height in pixels.
    ///   safetyInset: Optional border inset in pixels (default `1`) applied when interior size permits.
    ///   minimumHeight: Optional minimum vertical height threshold preventing degenerate slit crops.
    ///
    /// Returns:
    ///   An integer-aligned `CGRect` free of empty border pixels, or the full canvas rect if degenerate.
    static func largestInscribedRectangle(
        coverageMask: [UInt8],
        width: Int,
        height: Int,
        safetyInset: Int = 1,
        minimumHeight: Int = 0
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

        var tallArea = 0
        var tallX = 0
        var tallY = 0
        var tallW = 0
        var tallH = 0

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
                            if minimumHeight > 0 && rectH >= minimumHeight && area > tallArea {
                                tallArea = area
                                tallX = leftEdge
                                tallY = y - rectH + 1
                                tallW = rectW
                                tallH = rectH
                            }
                        }
                        stack.append(x)
                    }
                }
            }
        }

        if minimumHeight > 0 && tallArea > 0 && Double(tallArea) >= Double(bestArea) * 0.50 {
            bestArea = tallArea
            bestX = tallX
            bestY = tallY
            bestW = tallW
            bestH = tallH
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

/// Invertible smooth boundary-envelope warp field pulling irregular curved or slanted panorama
/// borders toward an aspect-ratio-preserving target rectangle `[targetLeft, targetRight] × [targetTop, targetBottom]`
/// proportionally to `amount ∈ [0, 1]`.
///
/// Preserves native single-frame vertical height (`targetBottom - targetTop ≈ medianColumnHeight`)
/// so diagonal multi-frame sweeps level smoothly without vertical stretching, while providing exact
/// closed-form `inverseMap` (for pixel resampling) and `forwardMap` (for alignment seams & features).
internal struct PanoramaBoundaryWarpField: Sendable {
    let width: Int
    let height: Int
    /// Warp strength in `[0.0, 1.0]` (`0.0` = identity, `1.0` = full target rectangle).
    let amount: Double
    /// Aspect-preserving horizontal target span in canvas coordinates.
    let targetLeft: Double
    let targetRight: Double
    /// Aspect-preserving vertical target span in canvas coordinates (`≈ medianColumnHeight`).
    let targetTop: Double
    let targetBottom: Double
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
        let targetW = max(4.0, targetRight - targetLeft)
        let targetH = max(4.0, targetBottom - targetTop)

        let lX = Self.sample1D(leftEnv, at: dstY)
        let rX = Self.sample1D(rightEnv, at: dstY)
        let u = (dstX - targetLeft) / targetW
        let fullSrcX = lX + u * (rX - lX)
        let srcX = dstX + amount * (fullSrcX - dstX)

        let tY = Self.sample1D(topEnv, at: srcX)
        let bY = Self.sample1D(bottomEnv, at: srcX)
        let v = (dstY - targetTop) / targetH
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
        let targetW = max(4.0, targetRight - targetLeft)
        let targetH = max(4.0, targetBottom - targetTop)

        let tY = Self.sample1D(topEnv, at: srcX)
        let bY = Self.sample1D(bottomEnv, at: srcX)
        let spanY = bY - tY
        let denomY = max(1e-4, (1.0 - amount) + amount * (spanY / targetH))
        let offsetY = amount * (tY - (targetTop / targetH) * spanY)
        let dstY = (srcY - offsetY) / denomY

        let lX = Self.sample1D(leftEnv, at: dstY)
        let rX = Self.sample1D(rightEnv, at: dstY)
        let spanX = rX - lX
        let denomX = max(1e-4, (1.0 - amount) + amount * (spanX / targetW))
        let offsetX = amount * (lX - (targetLeft / targetW) * spanX)
        let dstX = (srcX - offsetX) / denomX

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

/// Content-preserving Boundary Warp engine pulling irregular curved or slanted panorama edges
/// smoothly into an aspect-ratio-preserving rectangular band without cropping away sky or foreground.
internal enum PanoramaBoundaryWarper {
    private struct SendableReadPtr<T>: @unchecked Sendable {
        let base: UnsafePointer<T>
    }
    private struct SendableWritePtr<T>: @unchecked Sendable {
        let base: UnsafeMutablePointer<T>
    }

    /// Computes a smooth, aspect-preserving boundary-warp field from `rendered.coverageMask` and
    /// resamples the 16-bit panorama pixels and coverage mask proportionally to `amount ∈ (0.005, 1.0]`.
    ///
    /// Args:
    ///   rendered: 16-bit rendered panorama pixels and binary coverage mask.
    ///   amount: Requested `boundaryWarp` strength in `[0.0, 1.0]`.
    ///   willAutoCrop: Whether `largestInscribedRectangle` will crop residual border scallops afterward.
    ///     When `true`, uses pure C2 smooth envelopes free of piecewise clamping kinks.
    ///
    /// Returns:
    ///   Tuple `(warpedOutput, warpField)` containing the boundary-warped 16-bit output and its
    ///   exact bidirectional `PanoramaBoundaryWarpField` (or `nil` field if no warping was needed).
    static func apply(
        to rendered: PanoramaRenderedOutput,
        amount rawAmount: Double,
        willAutoCrop: Bool = true
    ) -> (output: PanoramaRenderedOutput, field: PanoramaBoundaryWarpField?) {
        let prepared = prepareFieldAndMask(
            coverageMask: rendered.coverageMask,
            width: rendered.width,
            height: rendered.height,
            amount: rawAmount,
            willAutoCrop: willAutoCrop
        )
        guard let field = prepared.field else {
            return (rendered, nil)
        }

        let dstRGBA16 = resampleCroppedRGBA16(
            from: rendered,
            field: field,
            cropX: 0,
            cropY: 0,
            cropWidth: rendered.width,
            cropHeight: rendered.height
        )
        let warped = PanoramaRenderedOutput(
            rgba16: dstRGBA16,
            coverageMask: prepared.warpedMask,
            width: rendered.width,
            height: rendered.height
        )
        return (warped, field)
    }

    /// Computes only the aspect-preserving `PanoramaBoundaryWarpField` and lightweight 1-byte/px warped
    /// coverage mask without allocating a 16-bit destination pixel buffer, allowing `MetalPanoramaService`
    /// to determine the final crop rectangle FIRST and resample directly into a single cropped `[UInt16]` buffer.
    static func prepareFieldAndMask(
        coverageMask: [UInt8],
        width w: Int,
        height h: Int,
        amount rawAmount: Double,
        willAutoCrop: Bool = true
    ) -> (field: PanoramaBoundaryWarpField?, warpedMask: [UInt8]) {
        let amount = min(1.0, max(0.0, rawAmount))
        guard amount > 0.005, w >= 16, h >= 16, coverageMask.count >= w * h else {
            return (nil, coverageMask)
        }

        var topRaw = [Double](repeating: -1.0, count: w)
        var botRaw = [Double](repeating: -1.0, count: w)
        var anyInvalid = false
        coverageMask.withUnsafeBufferPointer { mask in
            for y in 0..<h {
                let row = y * w
                for x in 0..<w {
                    if mask[row + x] != 0 {
                        if topRaw[x] < 0 { topRaw[x] = Double(y) }
                        botRaw[x] = Double(y)
                    } else {
                        anyInvalid = true
                    }
                }
            }
        }
        guard anyInvalid else {
            return (nil, coverageMask)
        }

        let spanMetrics = PanoramaAutoCropper.medianValidSpans(
            coverageMask: coverageMask,
            width: w,
            height: h
        )
        fillMissingEnvelope(&topRaw, defaultValue: 0.0)
        fillMissingEnvelope(&botRaw, defaultValue: Double(h - 1))

        let radiusX = max(12, min(1024, w / 16))
        let radiusY = max(8, min(512, h / 16))
        let topSmoothed = smoothEnvelope(topRaw, radius: radiusX)
        let botSmoothed = smoothEnvelope(botRaw, radius: radiusX)

        var topEnv = [Double](repeating: 0, count: w)
        var botEnv = [Double](repeating: Double(h - 1), count: w)
        for x in 0..<w {
            let t = willAutoCrop ? topSmoothed[x] : max(topSmoothed[x], topRaw[x] + 1.0)
            let b = willAutoCrop ? botSmoothed[x] : min(botSmoothed[x], botRaw[x] - 1.0)
            if b - t >= 4.0 {
                topEnv[x] = max(0.0, min(Double(h - 5), t))
                botEnv[x] = max(topEnv[x] + 4.0, min(Double(h - 1), b))
            } else {
                let mid = max(2.0, min(Double(h - 3), 0.5 * (topRaw[x] + botRaw[x])))
                topEnv[x] = mid - 2.0
                botEnv[x] = mid + 2.0
            }
        }
        if !willAutoCrop {
            let polishX = max(3, radiusX / 8)
            topEnv = smoothEnvelope(topEnv, radius: polishX)
            botEnv = smoothEnvelope(botEnv, radius: polishX)
        }

        let maxW = Double(w - 1)
        let maxH = Double(h - 1)
        let targetH = max(4.0, min(maxH, spanMetrics.medianColumnHeight - 1.0))
        let targetTop = max(0.0, min(maxH - targetH, spanMetrics.meanColumnMidY - targetH * 0.5))
        let targetBottom = min(maxH, targetTop + targetH)

        let tightMinX = max(0.0, min(maxW, Double(spanMetrics.tightBounds.minX)))
        let tightMaxX = max(tightMinX + 4.0, min(maxW, Double(spanMetrics.tightBounds.maxX - 1)))
        let targetLeft = tightMinX
        let targetRight = min(maxW, tightMaxX)

        var leftRaw = [Double](repeating: -1.0, count: h)
        var rightRaw = [Double](repeating: -1.0, count: h)
        coverageMask.withUnsafeBufferPointer { mask in
            for dstY in 0..<h {
                let v = max(0.0, min(1.0, (Double(dstY) - targetTop) / max(4.0, targetH)))
                var firstX = -1
                var lastX = -1
                for x in 0..<w {
                    let ySample = max(0, min(h - 1, Int((topRaw[x] + v * (botRaw[x] - topRaw[x])).rounded())))
                    if mask[ySample * w + x] != 0 {
                        firstX = x
                        break
                    }
                }
                if firstX >= 0 {
                    for x in stride(from: w - 1, through: firstX, by: -1) {
                        let ySample = max(0, min(h - 1, Int((topRaw[x] + v * (botRaw[x] - topRaw[x])).rounded())))
                        if mask[ySample * w + x] != 0 {
                            lastX = x
                            break
                        }
                    }
                    leftRaw[dstY] = Double(firstX)
                    rightRaw[dstY] = Double(max(firstX, lastX))
                }
            }
        }
        fillMissingEnvelope(&leftRaw, defaultValue: targetLeft)
        fillMissingEnvelope(&rightRaw, defaultValue: targetRight)

        let leftSmoothed = smoothEnvelope(leftRaw, radius: radiusY)
        let rightSmoothed = smoothEnvelope(rightRaw, radius: radiusY)

        var leftEnv = [Double](repeating: 0, count: h)
        var rightEnv = [Double](repeating: Double(w - 1), count: h)
        for y in 0..<h {
            let l = willAutoCrop ? leftSmoothed[y] : max(leftSmoothed[y], leftRaw[y] + 1.0)
            let r = willAutoCrop ? rightSmoothed[y] : min(rightSmoothed[y], rightRaw[y] - 1.0)
            if r - l >= 4.0 {
                leftEnv[y] = max(0.0, min(Double(w - 5), l))
                rightEnv[y] = max(leftEnv[y] + 4.0, min(Double(w - 1), r))
            } else {
                let mid = max(2.0, min(Double(w - 3), 0.5 * (leftRaw[y] + rightRaw[y])))
                leftEnv[y] = mid - 2.0
                rightEnv[y] = mid + 2.0
            }
        }
        if !willAutoCrop {
            let polishY = max(3, radiusY / 8)
            leftEnv = smoothEnvelope(leftEnv, radius: polishY)
            rightEnv = smoothEnvelope(rightEnv, radius: polishY)
        }

        let field = PanoramaBoundaryWarpField(
            width: w,
            height: h,
            amount: amount,
            targetLeft: targetLeft,
            targetRight: targetRight,
            targetTop: targetTop,
            targetBottom: targetBottom,
            topEnv: topEnv,
            bottomEnv: botEnv,
            leftEnv: leftEnv,
            rightEnv: rightEnv
        )
        let warpedMask = buildWarpedCoverageMask(sourceMask: coverageMask, field: field)
        return (field, warpedMask)
    }

    private static func buildWarpedCoverageMask(
        sourceMask: [UInt8],
        field: PanoramaBoundaryWarpField
    ) -> [UInt8] {
        let w = field.width
        let h = field.height
        let maxW = Double(w - 1)
        let maxH = Double(h - 1)
        var dstMask = [UInt8](repeating: 0, count: w * h)

        sourceMask.withUnsafeBufferPointer { srcMaskBuf in
            dstMask.withUnsafeMutableBufferPointer { dstMaskBuf in
                guard let srcMaskBase = srcMaskBuf.baseAddress,
                      let dstMaskBase = dstMaskBuf.baseAddress else { return }
                let sMask = SendableReadPtr(base: srcMaskBase)
                let dMask = SendableWritePtr(base: dstMaskBase)

                DispatchQueue.concurrentPerform(iterations: h) { y in
                    let dstY = Double(y)
                    let rowOff = y * w
                    let srcMPtr = sMask.base
                    let dstMPtr = dMask.base

                    for x in 0..<w {
                        let srcPt = field.inverseMap(dstX: Double(x), dstY: dstY)
                        guard srcPt.x >= -0.5, srcPt.x <= maxW + 0.5,
                              srcPt.y >= -0.5, srcPt.y <= maxH + 0.5 else {
                            continue
                        }
                        let sx = max(0.0, min(maxW, srcPt.x))
                        let sy = max(0.0, min(maxH, srcPt.y))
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

                        if m00 && m10 && m01 && m11 {
                            dstMPtr[rowOff + x] = 1
                        } else {
                            let wSum = (m00 ? (1.0 - fx) * (1.0 - fy) : 0.0)
                                + (m10 ? fx * (1.0 - fy) : 0.0)
                                + (m01 ? (1.0 - fx) * fy : 0.0)
                                + (m11 ? fx * fy : 0.0)
                            dstMPtr[rowOff + x] = wSum > 0.65 ? 1 : 0
                        }
                    }
                }
            }
        }
        return dstMask
    }

    /// Parallel 16-bit bilinear resampling of `rendered.rgba16` directly into a cropped destination sub-rectangle
    /// `(cropX, cropY, cropWidth, cropHeight)` under `field`, avoiding a full uncropped intermediate `[UInt16]` buffer.
    static func resampleCroppedRGBA16(
        from rendered: PanoramaRenderedOutput,
        field: PanoramaBoundaryWarpField,
        cropX: Int,
        cropY: Int,
        cropWidth: Int,
        cropHeight: Int
    ) -> [UInt16] {
        let w = rendered.width
        let h = rendered.height
        let maxW = Double(w - 1)
        let maxH = Double(h - 1)
        var dstRGBA16 = [UInt16](repeating: 0, count: cropWidth * cropHeight * 4)

        rendered.rgba16.withUnsafeBufferPointer { srcPxBuf in
            rendered.coverageMask.withUnsafeBufferPointer { srcMaskBuf in
                dstRGBA16.withUnsafeMutableBufferPointer { dstPxBuf in
                    guard let srcPxBase = srcPxBuf.baseAddress,
                          let srcMaskBase = srcMaskBuf.baseAddress,
                          let dstPxBase = dstPxBuf.baseAddress else { return }

                    let sPx = SendableReadPtr(base: srcPxBase)
                    let sMask = SendableReadPtr(base: srcMaskBase)
                    let dPx = SendableWritePtr(base: dstPxBase)

                    DispatchQueue.concurrentPerform(iterations: cropHeight) { localY in
                        let dstY = Double(cropY + localY)
                        let rowOff = localY * cropWidth
                        let srcPtr = sPx.base
                        let srcMPtr = sMask.base
                        let dstPtr = dPx.base

                        for localX in 0..<cropWidth {
                            let srcPt = field.inverseMap(dstX: Double(cropX + localX), dstY: dstY)
                            guard srcPt.x >= -0.5, srcPt.x <= maxW + 0.5,
                                  srcPt.y >= -0.5, srcPt.y <= maxH + 0.5 else {
                                continue
                            }
                            let sx = max(0.0, min(maxW, srcPt.x))
                            let sy = max(0.0, min(maxH, srcPt.y))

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

                            let outBase = (rowOff + localX) * 4
                            dstPtr[outBase + 0] = UInt16(max(0.0, min(65535.0, r.rounded())))
                            dstPtr[outBase + 1] = UInt16(max(0.0, min(65535.0, g.rounded())))
                            dstPtr[outBase + 2] = UInt16(max(0.0, min(65535.0, b.rounded())))
                            dstPtr[outBase + 3] = 65535
                        }
                    }
                }
            }
        }
        return dstRGBA16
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

    /// Three-pass box filter producing a C2-smooth cubic B-spline boundary envelope in `O(N)`.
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

        return boxPass(boxPass(boxPass(values)))
    }
}
