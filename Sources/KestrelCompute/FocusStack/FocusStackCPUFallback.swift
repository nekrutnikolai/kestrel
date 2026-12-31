import Accelerate
import CoreGraphics
import Foundation
import simd

/// Streaming CPU/Accelerate multi-scale Laplacian pyramid focus-fusion fallback engine.
///
/// Mirrors the exact mathematical formulation of `FocusStackShaders` (warping with feathered border
/// masks, symmetric 4-tap Gaussian downsampling, level-0 Modified-Laplacian + Tenengrad focus energy
/// with max-preserving fine-to-coarse propagation, separable 9-tap spatial smoothing, peak-forgetting
/// and bokeh-gated online weighted pyramid accumulation, and pyramid collapse) so headless CI
/// environments without a Metal GPU produce identical focus-stacked masters and color-coded
/// Source Coverage Maps.
internal final class FocusStackCPUAccumulator {
    struct LevelSpec {
        let width: Int
        let height: Int
    }

    let width: Int
    let height: Int
    let levels: [LevelSpec]

    // Running online weighted-mean pyramid accumulators (allocated once; O(1) w.r.t. slice count).
    private var accumBand: [[Float]]     // RGBA float per level (RGB holds fused band/base)
    private var accumWeight: [[Float]]   // R float per level
    private var bestEnergy: [[Float]]    // Per-level running peak smoothed focus energy
    private var winnerIndex: [UInt16]    // Level 0 winning slice index for Coverage Map

    // Reusable per-slice scratch buffers (reused across every slice).
    private var sliceGaussian: [[Float]]
    private var sliceEnergy: [[Float]]
    private var scratchEnergyB: [Float]

    init(width: Int, height: Int) {
        self.width = width
        self.height = height

        var specs: [LevelSpec] = []
        var w = width
        var h = height
        specs.append(LevelSpec(width: w, height: h))
        while specs.count < 7 && min(w, h) >= 32 {
            w = max(1, (w + 1) / 2)
            h = max(1, (h + 1) / 2)
            specs.append(LevelSpec(width: w, height: h))
        }
        self.levels = specs

        self.accumBand = specs.map { [Float](repeating: 0, count: $0.width * $0.height * 4) }
        self.accumWeight = specs.map { [Float](repeating: 0, count: $0.width * $0.height) }
        self.bestEnergy = specs.map { [Float](repeating: -1.0, count: $0.width * $0.height) }
        self.winnerIndex = [UInt16](repeating: 0, count: width * height)
        self.sliceGaussian = specs.map { [Float](repeating: 0, count: $0.width * $0.height * 4) }
        self.sliceEnergy = specs.map { [Float](repeating: 0, count: $0.width * $0.height) }
        self.scratchEnergyB = [Float](repeating: 0, count: width * height)
    }

    /// Streams a single aligned slice into the running pyramid accumulators.
    func accumulateSlice(
        rgba: [Float],
        srcWidth: Int,
        srcHeight: Int,
        sliceIndex: Int,
        transform: FocusStackAlignmentTransform
    ) {
        // 1. Warp into sliceGaussian[0] with feathered valid mask in alpha channel.
        warpSlice(
            src: rgba,
            srcWidth: srcWidth,
            srcHeight: srcHeight,
            transform: transform,
            dst: &sliceGaussian[0]
        )

        // 2. Build Gaussian pyramid for this slice.
        for l in 0..<(levels.count - 1) {
            downsample(
                src: sliceGaussian[l],
                srcSpec: levels[l],
                dst: &sliceGaussian[l + 1],
                dstSpec: levels[l + 1]
            )
        }

        // 3. Build fine-focus guided energy pyramid, smooth spatially, and online-accumulate.
        let totalLevels = levels.count
        for l in 0..<totalLevels {
            let spec = levels[l]
            let isBase = (l == totalLevels - 1)
            let power: Float
            let epsilon: Float = 1e-6
            if totalLevels == 1 {
                power = 4.25
            } else if isBase {
                power = 3.5
            } else {
                let frac = Float(l) / Float(max(1, totalLevels - 2))
                power = 4.5 - 1.0 * frac
            }

            if l == 0 {
                computeEnergy(
                    curr: sliceGaussian[0],
                    currSpec: spec,
                    coarse: isBase ? nil : sliceGaussian[1],
                    coarseSpec: isBase ? nil : levels[1],
                    outEnergy: &sliceEnergy[0]
                )
            } else {
                let prevEnergy = sliceEnergy[l - 1]
                downsampleEnergy(
                    srcEnergy: prevEnergy,
                    srcSpec: levels[l - 1],
                    currLevel: sliceGaussian[l],
                    dstSpec: spec,
                    dstEnergy: &sliceEnergy[l]
                )
            }

            blurEnergyH(src: sliceEnergy[l], spec: spec, dst: &scratchEnergyB)
            blurEnergyV(src: scratchEnergyB, spec: spec, dst: &sliceEnergy[l])

            accumulateLevel(
                levelIndex: l,
                sliceIndex: UInt16(clamping: sliceIndex),
                isBase: isBase,
                weightPower: power,
                energyEpsilon: epsilon
            )
        }
    }

    /// Collapses the fused Laplacian pyramid and renders both the fused `CGImage` and
    /// color-coded Source Coverage Map `CGImage`.
    func finalize(colorSpace: CGColorSpace, sliceCount: Int) -> (fused: CGImage, coverageMap: CGImage)? {
        let totalLevels = levels.count
        // Copy coarsest fused base into sliceGaussian[totalLevels - 1]
        sliceGaussian[totalLevels - 1] = accumBand[totalLevels - 1]

        // Collapse from coarsest to level 0
        if totalLevels > 1 {
            for l in stride(from: totalLevels - 2, through: 0, by: -1) {
                let spec = levels[l]
                let coarseSpec = levels[l + 1]
                let coarse = sliceGaussian[l + 1]
                let band = accumBand[l]
                var recon = [Float](repeating: 0, count: spec.width * spec.height * 4)

                let w = spec.width
                let h = spec.height
                for y in 0..<h {
                    let cy = (Float(y) + 0.5) * (Float(coarseSpec.height) / Float(h)) - 0.5
                    for x in 0..<w {
                        let cx = (Float(x) + 0.5) * (Float(coarseSpec.width) / Float(w)) - 0.5
                        let expRGB = sampleRGBBilinear(coarse, width: coarseSpec.width, height: coarseSpec.height, x: cx, y: cy)
                        let idx = (y * w + x) * 4
                        recon[idx]     = expRGB.x + band[idx]
                        recon[idx + 1] = expRGB.y + band[idx + 1]
                        recon[idx + 2] = expRGB.z + band[idx + 2]
                        recon[idx + 3] = 1.0
                    }
                }
                sliceGaussian[l] = recon
            }
        }

        let fusedRGBA = sliceGaussian[0]
        guard let fusedCG = Self.make16BitCGImage(
            rgbaFloat: fusedRGBA,
            width: width,
            height: height,
            colorSpace: colorSpace
        ) else {
            return nil
        }

        guard let mapCG = Self.makeCoverageMapCGImage(
            winnerIndex: winnerIndex,
            fusedRGBA: fusedRGBA,
            width: width,
            height: height,
            sliceCount: sliceCount,
            colorSpace: colorSpace
        ) else {
            return nil
        }

        return (fusedCG, mapCG)
    }

    // MARK: - Kernels (CPU Mirror)

    private func warpSlice(
        src: [Float],
        srcWidth: Int,
        srcHeight: Int,
        transform: FocusStackAlignmentTransform,
        dst: inout [Float]
    ) {
        let gain = transform.exposureGain
        if transform.isIdentity && srcWidth == width && srcHeight == height {
            let count = width * height
            for i in 0..<count {
                let off = i * 4
                dst[off]     = max(0, src[off] * gain)
                dst[off + 1] = max(0, src[off + 1] * gain)
                dst[off + 2] = max(0, src[off + 2] * gain)
                dst[off + 3] = 1.0
            }
            return
        }

        let inv = transform.invTransform
        let maxSrcX = Float(srcWidth - 1)
        let maxSrcY = Float(srcHeight - 1)

        for y in 0..<height {
            let fy = Float(y)
            let rowOff = y * width
            for x in 0..<width {
                let p = inv * SIMD3<Float>(Float(x), fy, 1.0)
                let invZ = abs(p.z) > 1e-6 ? (1.0 / p.z) : 1.0
                let sx = p.x * invZ
                let sy = p.y * invZ

                let edgeDist = min(min(sx, maxSrcX - sx), min(sy, maxSrcY - sy))
                let valid = smoothstep(-0.5, 8.0, edgeDist)
                let rgb = sampleRGBBilinear(src, width: srcWidth, height: srcHeight, x: sx, y: sy) * gain

                let dstIdx = (rowOff + x) * 4
                dst[dstIdx]     = max(0, rgb.x)
                dst[dstIdx + 1] = max(0, rgb.y)
                dst[dstIdx + 2] = max(0, rgb.z)
                dst[dstIdx + 3] = valid
            }
        }
    }

    private func downsample(
        src: [Float],
        srcSpec: LevelSpec,
        dst: inout [Float],
        dstSpec: LevelSpec
    ) {
        let weights: [Float] = [0.125, 0.375, 0.375, 0.125]
        let scaleX = Float(srcSpec.width) / Float(dstSpec.width)
        let scaleY = Float(srcSpec.height) / Float(dstSpec.height)
        let maxX = srcSpec.width - 1
        let maxY = srcSpec.height - 1

        for y in 0..<dstSpec.height {
            let centerY = (Float(y) + 0.5) * scaleY - 0.5
            let baseY = Int(floor(centerY)) - 1
            for x in 0..<dstSpec.width {
                let centerX = (Float(x) + 0.5) * scaleX - 0.5
                let baseX = Int(floor(centerX)) - 1

                var r: Float = 0
                var g: Float = 0
                var b: Float = 0
                var a: Float = 0

                for dy in 0..<4 {
                    let sy = max(0, min(maxY, baseY + dy))
                    let wy = weights[dy]
                    let rowOff = sy * srcSpec.width
                    for dx in 0..<4 {
                        let sx = max(0, min(maxX, baseX + dx))
                        let w = wy * weights[dx]
                        let idx = (rowOff + sx) * 4
                        r += src[idx] * w
                        g += src[idx + 1] * w
                        b += src[idx + 2] * w
                        a += src[idx + 3] * w
                    }
                }

                let dstIdx = (y * dstSpec.width + x) * 4
                dst[dstIdx]     = r
                dst[dstIdx + 1] = g
                dst[dstIdx + 2] = b
                dst[dstIdx + 3] = a
            }
        }
    }

    private func computeEnergy(
        curr: [Float],
        currSpec: LevelSpec,
        coarse: [Float]?,
        coarseSpec: LevelSpec?,
        outEnergy: inout [Float]
    ) {
        let w = currSpec.width
        let h = currSpec.height
        let maxX = w - 1
        let maxY = h - 1

        @inline(__always)
        func lumaAt(_ x: Int, _ y: Int) -> Float {
            let cx = max(0, min(maxX, x))
            let cy = max(0, min(maxY, y))
            let idx = (cy * w + cx) * 4
            return 0.2126 * curr[idx] + 0.7152 * curr[idx + 1] + 0.0722 * curr[idx + 2]
        }

        for y in 0..<h {
            let rowOff = y * w
            for x in 0..<w {
                let pxIdx = (rowOff + x) * 4
                let valid = max(0, min(1, curr[pxIdx + 3]))
                if valid <= 1e-5 {
                    outEnergy[rowOff + x] = 0
                    continue
                }

                let c = 0.2126 * curr[pxIdx] + 0.7152 * curr[pxIdx + 1] + 0.0722 * curr[pxIdx + 2]
                let l = lumaAt(x - 1, y)
                let r = lumaAt(x + 1, y)
                let t = lumaAt(x, y - 1)
                let b = lumaAt(x, y + 1)
                let tl = lumaAt(x - 1, y - 1)
                let tr = lumaAt(x + 1, y - 1)
                let bl = lumaAt(x - 1, y + 1)
                let br = lumaAt(x + 1, y + 1)

                let mlCard = abs(2 * c - l - r) + abs(2 * c - t - b)
                let mlDiag = 0.5 * (abs(2 * c - tl - br) + abs(2 * c - tr - bl))

                let gx = -tl - 2 * l - bl + tr + 2 * r + br
                let gy = -tl - 2 * t - tr + bl + 2 * b + br
                let tenengrad = sqrt(gx * gx + gy * gy) * 0.25

                var bandMag: Float = 0
                if let coarse, let coarseSpec {
                    let cx = (Float(x) + 0.5) * (Float(coarseSpec.width) / Float(w)) - 0.5
                    let cy = (Float(y) + 0.5) * (Float(coarseSpec.height) / Float(h)) - 0.5
                    let expRGB = sampleRGBBilinear(coarse, width: coarseSpec.width, height: coarseSpec.height, x: cx, y: cy)
                    let dr = curr[pxIdx] - expRGB.x
                    let dg = curr[pxIdx + 1] - expRGB.y
                    let db = curr[pxIdx + 2] - expRGB.z
                    bandMag = sqrt(dr * dr + dg * dg + db * db)
                }

                outEnergy[rowOff + x] = max(0, (0.50 * (mlCard + mlDiag) + 0.35 * tenengrad + 0.55 * bandMag) * valid)
            }
        }
    }

    private func downsampleEnergy(
        srcEnergy: [Float],
        srcSpec: LevelSpec,
        currLevel: [Float],
        dstSpec: LevelSpec,
        dstEnergy: inout [Float]
    ) {
        let weights: [Float] = [0.125, 0.375, 0.375, 0.125]
        let scaleX = Float(srcSpec.width) / Float(dstSpec.width)
        let scaleY = Float(srcSpec.height) / Float(dstSpec.height)
        let maxX = srcSpec.width - 1
        let maxY = srcSpec.height - 1

        for y in 0..<dstSpec.height {
            let centerY = (Float(y) + 0.5) * scaleY - 0.5
            let baseY = Int(floor(centerY)) - 1
            let dstRowOff = y * dstSpec.width
            for x in 0..<dstSpec.width {
                let valid = max(0, min(1, currLevel[(dstRowOff + x) * 4 + 3]))
                if valid <= 1e-5 {
                    dstEnergy[dstRowOff + x] = 0
                    continue
                }

                let centerX = (Float(x) + 0.5) * scaleX - 0.5
                let baseX = Int(floor(centerX)) - 1

                var avgE: Float = 0
                var maxE: Float = 0
                for dy in 0..<4 {
                    let sy = max(0, min(maxY, baseY + dy))
                    let wy = weights[dy]
                    let srcRowOff = sy * srcSpec.width
                    var rowAvg: Float = 0
                    for dx in 0..<4 {
                        let sx = max(0, min(maxX, baseX + dx))
                        let e = max(0, srcEnergy[srcRowOff + sx])
                        rowAvg += e * weights[dx]
                        if (dx == 1 || dx == 2) && (dy == 1 || dy == 2) {
                            maxE = max(maxE, e)
                        }
                    }
                    avgE += rowAvg * wy
                }

                dstEnergy[dstRowOff + x] = max(0, (0.55 * maxE + 0.45 * avgE) * valid)
            }
        }
    }

    private func blurEnergyH(src: [Float], spec: LevelSpec, dst: inout [Float]) {
        let k: [Float] = [
            0.028532, 0.067234, 0.124009, 0.179044, 0.202360,
            0.179044, 0.124009, 0.067234, 0.028532
        ]
        let w = spec.width
        let h = spec.height
        let maxX = w - 1

        for y in 0..<h {
            let rowOff = y * w
            for x in 0..<w {
                var sum: Float = 0
                for i in -4...4 {
                    let sx = max(0, min(maxX, x + i))
                    sum += src[rowOff + sx] * k[i + 4]
                }
                dst[rowOff + x] = sum
            }
        }
    }

    private func blurEnergyV(src: [Float], spec: LevelSpec, dst: inout [Float]) {
        let k: [Float] = [
            0.028532, 0.067234, 0.124009, 0.179044, 0.202360,
            0.179044, 0.124009, 0.067234, 0.028532
        ]
        let w = spec.width
        let h = spec.height
        let maxY = h - 1

        for y in 0..<h {
            let rowOff = y * w
            for x in 0..<w {
                var sum: Float = 0
                for i in -4...4 {
                    let sy = max(0, min(maxY, y + i))
                    sum += src[sy * w + x] * k[i + 4]
                }
                dst[rowOff + x] = sum
            }
        }
    }

    private func accumulateLevel(
        levelIndex l: Int,
        sliceIndex: UInt16,
        isBase: Bool,
        weightPower: Float,
        energyEpsilon: Float
    ) {
        let spec = levels[l]
        let w = spec.width
        let h = spec.height
        let curr = sliceGaussian[l]
        let coarse = isBase ? nil : sliceGaussian[l + 1]
        let coarseSpec = isBase ? nil : levels[l + 1]
        let smoothed = sliceEnergy[l]
        let updateWinner = (l == 0)

        for y in 0..<h {
            let rowOff = y * w
            for x in 0..<w {
                let pxOff = (rowOff + x) * 4
                let valid = max(0, min(1, curr[pxOff + 3]))
                if valid <= 1e-5 { continue }

                var br = curr[pxOff]
                var bg = curr[pxOff + 1]
                var bb = curr[pxOff + 2]
                if let coarse, let coarseSpec {
                    let cx = (Float(x) + 0.5) * (Float(coarseSpec.width) / Float(w)) - 0.5
                    let cy = (Float(y) + 0.5) * (Float(coarseSpec.height) / Float(h)) - 0.5
                    let expRGB = sampleRGBBilinear(coarse, width: coarseSpec.width, height: coarseSpec.height, x: cx, y: cy)
                    br -= expRGB.x
                    bg -= expRGB.y
                    bb -= expRGB.z
                }

                let flatIdx = rowOff + x
                let e = max(0, smoothed[flatIdx])
                let best = bestEnergy[l][flatIdx]
                var oldW = accumWeight[l][flatIdx]
                // Scale (e + epsilon) by 1000.0 to match FocusStackShaders Float32 dynamic range;
                // the constant factor cancels identically in the weighted average.
                var weight = valid * pow((e + energyEpsilon) * 1000.0, weightPower)

                if best < 0 {
                    bestEnergy[l][flatIdx] = (valid > 0.5) ? e : (e * valid)
                    if updateWinner {
                        winnerIndex[flatIdx] = sliceIndex
                    }
                    oldW = 0
                } else if e > best && valid > 0.5 {
                    let ratio = max(0, min(1, (best + energyEpsilon) / (e + energyEpsilon)))
                    let r2 = ratio * ratio
                    let decay = r2 * r2 * r2
                    oldW *= decay
                    bestEnergy[l][flatIdx] = e
                    if updateWinner {
                        winnerIndex[flatIdx] = sliceIndex
                    }
                } else {
                    let ratio = max(0, min(1, (e + energyEpsilon) / (best + energyEpsilon)))
                    let gate = smoothstep(0.22, 0.50, ratio)
                    weight *= gate
                }

                if weight <= 1e-20 && oldW > 0 {
                    continue
                }

                let newW = oldW + weight
                let alpha: Float = (newW > 1e-25) ? (weight / newW) : 0
                if oldW <= 1e-25 {
                    accumBand[l][pxOff]     = br
                    accumBand[l][pxOff + 1] = bg
                    accumBand[l][pxOff + 2] = bb
                } else {
                    accumBand[l][pxOff]     += alpha * (br - accumBand[l][pxOff])
                    accumBand[l][pxOff + 1] += alpha * (bg - accumBand[l][pxOff + 1])
                    accumBand[l][pxOff + 2] += alpha * (bb - accumBand[l][pxOff + 2])
                }
                accumBand[l][pxOff + 3] = 1.0
                accumWeight[l][flatIdx] = newW
            }
        }
    }

    // MARK: - Helpers & CGImage Encoders

    private func sampleRGBBilinear(_ buf: [Float], width: Int, height: Int, x: Float, y: Float) -> SIMD3<Float> {
        let cx = max(0, min(Float(width - 1), x))
        let cy = max(0, min(Float(height - 1), y))
        let x0 = Int(cx)
        let y0 = Int(cy)
        let x1 = min(width - 1, x0 + 1)
        let y1 = min(height - 1, y0 + 1)
        let fx = cx - Float(x0)
        let fy = cy - Float(y0)

        let i00 = (y0 * width + x0) * 4
        let i10 = (y0 * width + x1) * 4
        let i01 = (y1 * width + x0) * 4
        let i11 = (y1 * width + x1) * 4

        let c00 = SIMD3<Float>(buf[i00], buf[i00 + 1], buf[i00 + 2])
        let c10 = SIMD3<Float>(buf[i10], buf[i10 + 1], buf[i10 + 2])
        let c01 = SIMD3<Float>(buf[i01], buf[i01 + 1], buf[i01 + 2])
        let c11 = SIMD3<Float>(buf[i11], buf[i11 + 1], buf[i11 + 2])

        let top = c00 + fx * (c10 - c00)
        let bot = c01 + fx * (c11 - c01)
        return top + fy * (bot - top)
    }

    private func smoothstep(_ edge0: Float, _ edge1: Float, _ x: Float) -> Float {
        let t = max(0, min(1, (x - edge0) / (edge1 - edge0)))
        return t * t * (3 - 2 * t)
    }

    /// Converts a `CGImage` into a Display P3 linear-range `[0, 1]` RGBA Float32 buffer.
    static func extractRGBAFloat(from image: CGImage, colorSpace: CGColorSpace) -> [Float]? {
        let w = image.width
        let h = image.height
        guard w > 0, h > 0 else { return nil }

        var pixels = [UInt16](repeating: 0, count: w * h * 4)
        let bitmapInfo = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue
        )
        let drew: Bool = pixels.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress,
                  let ctx = CGContext(
                    data: base,
                    width: w,
                    height: h,
                    bitsPerComponent: 16,
                    bytesPerRow: w * 8,
                    space: colorSpace,
                    bitmapInfo: bitmapInfo.rawValue
                  ) else {
                return false
            }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drew else { return nil }

        var floats = [Float](repeating: 0, count: w * h * 4)
        vDSP_vfltu16(pixels, 1, &floats, 1, vDSP_Length(pixels.count))
        var inv65535: Float = 1.0 / 65535.0
        vDSP_vsmul(floats, 1, &inv65535, &floats, 1, vDSP_Length(floats.count))
        return floats
    }

    /// Creates a lossless 16-bit Display P3 `CGImage` from an RGBA Float32 buffer.
    static func make16BitCGImage(
        rgbaFloat: [Float],
        width: Int,
        height: Int,
        colorSpace: CGColorSpace
    ) -> CGImage? {
        let count = width * height
        guard rgbaFloat.count >= count * 4 else { return nil }
        var u16 = [UInt16](repeating: 65535, count: count * 4)
        for i in 0..<count {
            let off = i * 4
            let r = rgbaFloat[off].isFinite ? max(0, min(1, rgbaFloat[off])) : 0
            let g = rgbaFloat[off + 1].isFinite ? max(0, min(1, rgbaFloat[off + 1])) : 0
            let b = rgbaFloat[off + 2].isFinite ? max(0, min(1, rgbaFloat[off + 2])) : 0
            u16[off]     = UInt16((r * 65535.0).rounded())
            u16[off + 1] = UInt16((g * 65535.0).rounded())
            u16[off + 2] = UInt16((b * 65535.0).rounded())
            u16[off + 3] = 65535
        }
        let data = u16.withUnsafeBytes { Data($0) }
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let bitmapInfo = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue
        )
        return CGImage(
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
        )
    }

    /// Creates a color-coded 8-bit Display P3 Source Coverage Map `CGImage`.
    static func makeCoverageMapCGImage(
        winnerIndex: [UInt16],
        fusedRGBA: [Float],
        width: Int,
        height: Int,
        sliceCount: Int,
        colorSpace: CGColorSpace
    ) -> CGImage? {
        let count = width * height
        guard winnerIndex.count >= count, fusedRGBA.count >= count * 4 else { return nil }
        var bytes = [UInt8](repeating: 255, count: count * 4)

        for i in 0..<count {
            let idx = Int(winnerIndex[i])
            let palette = MetalFocusStackService.paletteColor(forSliceIndex: idx, totalSlices: sliceCount)
            let off = i * 4
            let r = fusedRGBA[off].isFinite ? max(0, min(1, fusedRGBA[off])) : 0
            let g = fusedRGBA[off + 1].isFinite ? max(0, min(1, fusedRGBA[off + 1])) : 0
            let b = fusedRGBA[off + 2].isFinite ? max(0, min(1, fusedRGBA[off + 2])) : 0
            let y = 0.2126 * r + 0.7152 * g + 0.0722 * b
            let shade = 0.50 + 0.50 * y
            bytes[off]     = UInt8(max(0, min(255, Int((palette.x * shade * 255.0).rounded()))))
            bytes[off + 1] = UInt8(max(0, min(255, Int((palette.y * shade * 255.0).rounded()))))
            bytes[off + 2] = UInt8(max(0, min(255, Int((palette.z * shade * 255.0).rounded()))))
            bytes[off + 3] = 255
        }

        let data = Data(bytes)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let bitmapInfo = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        )
        return CGImage(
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
        )
    }

    /// Creates a solid single-slice coverage map for the degenerate 1-slice case.
    static func makeSingleSliceCoverageMap(
        reference: CGImage,
        colorSpace: CGColorSpace
    ) -> CGImage? {
        guard let rgba = extractRGBAFloat(from: reference, colorSpace: colorSpace) else { return nil }
        let winners = [UInt16](repeating: 0, count: reference.width * reference.height)
        return makeCoverageMapCGImage(
            winnerIndex: winners,
            fusedRGBA: rgba,
            width: reference.width,
            height: reference.height,
            sliceCount: 1,
            colorSpace: colorSpace
        )
    }
}
