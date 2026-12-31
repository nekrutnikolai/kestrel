import Accelerate
import CoreGraphics
import CoreVideo
import Foundation
import Vision

/// Downscaled grayscale raster retained briefly during pairwise signal extraction.
internal struct WorkingGrayscaleBuffer: Sendable {
    let width: Int
    let height: Int
    let pixels: [Float]
}

/// Quantitative focus-shift metrics between two consecutive tile sharpness profiles.
internal struct PairwiseFocusShiftMetrics: Sendable {
    /// L1 distance (`0...2`) between normalized tile sharpness distributions.
    let distributionL1Delta: Double
    /// Euclidean distance between focus-peak centroids in normalized `[0, 1]` space.
    let centroidShift: Double
    /// Fraction of textured tiles that increased gradient-energy sharpness by `>= 2.4x`.
    let gainingTileFraction: Double
    /// Fraction of textured tiles that decreased gradient-energy sharpness by `>= 2.4x`.
    let losingTileFraction: Double
    /// `true` when at least `16%` of textured tiles gain `>= 2.4x` sharpness while at least `16%` simultaneously lose `>= 2.4x`.
    let hasBidirectionalFlip: Bool
}

/// Sequence-level focus-shift summary across a stationary run of frames.
internal struct RunFocusShiftSummary: Sendable {
    /// Number of distinct frames that each win a significant share of focus-winning (`>= 2.2x` over sequence min) textured tiles.
    let distinctWinningFrames: Int
    /// Fraction of textured tiles whose sharpness modulates by `>= 2.5x` (`maxVal / max(1.0, minVal)`) across the run.
    let modulatedTileFraction: Double
    /// Mean pairwise L1 distribution shift across consecutive frames.
    let meanDistributionDelta: Double
    /// Maximum pairwise L1 distribution shift across consecutive frames.
    let maxDistributionDelta: Double
    /// Maximum focus-peak centroid excursion across frames in the run.
    let maxCentroidExcursion: Double
    /// Number of consecutive frame pairs exhibiting a bidirectional focus flip.
    let bidirectionalPairCount: Int
}

/// Internal visual, geometric, and image-quality signal extractor built on Vision and Accelerate `vDSP`.
internal struct FrameSignalExtractor: Sendable {
    let workingDimension: Int

    init(workingDimension: Int = 256) {
        self.workingDimension = max(64, workingDimension)
    }

    // MARK: - Grayscale Raster & Accelerate vDSP Tile Sharpness Profile

    /// Renders a `CGImage` into a square float grayscale working buffer for fast `vDSP` analysis.
    func makeGrayscaleBuffer(from cgImage: CGImage, size: Int? = nil) -> WorkingGrayscaleBuffer? {
        let dim = size ?? workingDimension
        var bytes = [UInt8](repeating: 0, count: dim * dim)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: &bytes,
            width: dim,
            height: dim,
            bitsPerComponent: 8,
            bytesPerRow: dim,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return nil
        }
        ctx.interpolationQuality = .medium
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: dim, height: dim))

        var floats = [Float](repeating: 0, count: dim * dim)
        vDSP_vfltu8(bytes, 1, &floats, 1, vDSP_Length(bytes.count))
        return WorkingGrayscaleBuffer(width: dim, height: dim, pixels: floats)
    }

    /// Computes an $N \times N$ spatial tile sharpness profile using vectorized Accelerate `vDSP` finite differences.
    func computeTileSharpnessProfile(
        from buffer: WorkingGrayscaleBuffer,
        gridSize: Int
    ) -> TileSharpnessProfile {
        let nGrid = min(max(gridSize, 4), 16)
        let width = buffer.width
        let height = buffer.height
        let tileCount = nGrid * nGrid

        guard width >= nGrid * 4, height >= nGrid * 4 else {
            return TileSharpnessProfile(
                gridSize: nGrid,
                tileSharpness: [Double](repeating: 0, count: tileCount),
                normalizedDistribution: [Double](repeating: 0, count: tileCount),
                focusCentroidX: 0.5,
                focusCentroidY: 0.5,
                peakTileIndex: 0,
                peakSharpness: 0,
                meanSharpness: 0
            )
        }

        // Compute squared gradient magnitude across all interior pixels in vectorized row passes.
        var gradEnergy = [Float](repeating: 0, count: width * height)
        let interiorW = width - 2
        var gxBuf = [Float](repeating: 0, count: interiorW)
        var gyBuf = [Float](repeating: 0, count: interiorW)
        var rowEnergyBuf = [Float](repeating: 0, count: interiorW)

        buffer.pixels.withUnsafeBufferPointer { srcPtr in
            guard let srcBase = srcPtr.baseAddress else { return }
            gradEnergy.withUnsafeMutableBufferPointer { dstPtr in
                guard let dstBase = dstPtr.baseAddress else { return }
                let len = vDSP_Length(interiorW)
                for y in 1..<(height - 1) {
                    let rowCenter = srcBase + y * width + 1
                    let rowLeft = rowCenter - 1
                    let rowRight = rowCenter + 1
                    let rowUp = srcBase + (y - 1) * width + 1
                    let rowDown = srcBase + (y + 1) * width + 1

                    vDSP_vsub(rowLeft, 1, rowRight, 1, &gxBuf, 1, len)
                    vDSP_vsub(rowUp, 1, rowDown, 1, &gyBuf, 1, len)
                    vDSP_vsq(gxBuf, 1, &gxBuf, 1, len)
                    vDSP_vsq(gyBuf, 1, &gyBuf, 1, len)
                    vDSP_vadd(gxBuf, 1, gyBuf, 1, &rowEnergyBuf, 1, len)

                    let dstRow = dstBase + y * width + 1
                    dstRow.update(from: rowEnergyBuf, count: interiorW)
                }
            }
        }

        var tileScores = [Double](repeating: 0, count: tileCount)
        let tileWFloat = Double(width) / Double(nGrid)
        let tileHFloat = Double(height) / Double(nGrid)

        gradEnergy.withUnsafeBufferPointer { energyPtr in
            buffer.pixels.withUnsafeBufferPointer { lumaPtr in
                guard let eBase = energyPtr.baseAddress, let lBase = lumaPtr.baseAddress else { return }
                for ty in 0..<nGrid {
                    let yStart = max(1, Int((Double(ty) * tileHFloat).rounded(.down)))
                    let yEnd = min(height - 1, Int((Double(ty + 1) * tileHFloat).rounded(.down)))
                    guard yEnd > yStart else { continue }

                    for tx in 0..<nGrid {
                        let xStart = max(1, Int((Double(tx) * tileWFloat).rounded(.down)))
                        let xEnd = min(width - 1, Int((Double(tx + 1) * tileWFloat).rounded(.down)))
                        let spanW = xEnd - xStart
                        guard spanW > 0 else { continue }

                        var energySum: Float = 0
                        var lumaSum: Float = 0
                        let spanLen = vDSP_Length(spanW)
                        for y in yStart..<yEnd {
                            let offset = y * width + xStart
                            var rowE: Float = 0
                            var rowL: Float = 0
                            vDSP_sve(eBase + offset, 1, &rowE, spanLen)
                            vDSP_sve(lBase + offset, 1, &rowL, spanLen)
                            energySum += rowE
                            lumaSum += rowL
                        }

                        let count = Double((yEnd - yStart) * spanW)
                        let meanGradSq = Double(energySum) / count
                        let meanLuma = max(24.0, Double(lumaSum) / count)
                        tileScores[ty * nGrid + tx] = meanGradSq * (128.0 / meanLuma)
                    }
                }
            }
        }

        let total = tileScores.reduce(0, +)
        let meanSharpness = total / Double(tileCount)
        let normalized: [Double] = total > 1e-6
            ? tileScores.map { $0 / total }
            : [Double](repeating: 0, count: tileCount)

        var peakIndex = 0
        var peakVal = -1.0
        for (i, val) in tileScores.enumerated() where val > peakVal {
            peakVal = val
            peakIndex = i
        }
        peakVal = max(0, peakVal)

        // Focus centroid weighted by above-median squared excess sharpness to isolate the active focus plane.
        let sortedScores = tileScores.sorted()
        let medianScore = sortedScores[tileCount / 2]
        var weightSum = 0.0
        var weightedX = 0.0
        var weightedY = 0.0

        for ty in 0..<nGrid {
            let cy = (Double(ty) + 0.5) / Double(nGrid)
            for tx in 0..<nGrid {
                let cx = (Double(tx) + 0.5) / Double(nGrid)
                let excess = max(0.0, tileScores[ty * nGrid + tx] - medianScore)
                let w = excess * excess
                if w > 0 {
                    weightSum += w
                    weightedX += w * cx
                    weightedY += w * cy
                }
            }
        }

        let centroidX = weightSum > 1e-9 ? (weightedX / weightSum) : 0.5
        let centroidY = weightSum > 1e-9 ? (weightedY / weightSum) : 0.5

        return TileSharpnessProfile(
            gridSize: nGrid,
            tileSharpness: tileScores,
            normalizedDistribution: normalized,
            focusCentroidX: centroidX,
            focusCentroidY: centroidY,
            peakTileIndex: peakIndex,
            peakSharpness: peakVal,
            meanSharpness: meanSharpness
        )
    }

    // MARK: - Focus-Shift Detection

    /// Compares two consecutive tile sharpness profiles to quantify genuine defocus-to-focus plane movement.
    ///
    /// Note:
    ///   Requires `>= 2.4x` gradient-energy ratio for a tile to register as gaining or losing focus, and
    ///   at least `16%` of textured tiles gaining simultaneously with `>= 16%` losing for `hasBidirectionalFlip`.
    ///   This prevents subtle feather jitter, blinking, or breeze in handheld bursts from mimicking a focus stack.
    ///
    /// Args:
    ///   prev: Preceding frame's spatial tile sharpness profile.
    ///   curr: Current frame's spatial tile sharpness profile.
    ///
    /// Returns:
    ///   `PairwiseFocusShiftMetrics` summarizing L1 distribution shift, centroid travel, and bidirectional tile ratios.
    func measurePairwiseFocusShift(
        from prev: TileSharpnessProfile,
        to curr: TileSharpnessProfile
    ) -> PairwiseFocusShiftMetrics {
        guard prev.tileSharpness.count == curr.tileSharpness.count, !prev.tileSharpness.isEmpty else {
            return PairwiseFocusShiftMetrics(
                distributionL1Delta: 0,
                centroidShift: 0,
                gainingTileFraction: 0,
                losingTileFraction: 0,
                hasBidirectionalFlip: false
            )
        }

        var l1 = 0.0
        for i in 0..<prev.normalizedDistribution.count {
            l1 += abs(prev.normalizedDistribution[i] - curr.normalizedDistribution[i])
        }

        let centroidShift = hypot(
            curr.focusCentroidX - prev.focusCentroidX,
            curr.focusCentroidY - prev.focusCentroidY
        )

        let textureFloor = max(12.0, 0.15 * max(prev.meanSharpness, curr.meanSharpness))
        var texturedCount = 0
        var gainingCount = 0
        var losingCount = 0

        for i in 0..<prev.tileSharpness.count {
            let a = prev.tileSharpness[i]
            let b = curr.tileSharpness[i]
            let peak = max(a, b)
            guard peak >= textureFloor else { continue }
            texturedCount += 1

            let baseline = max(1.0, min(a, b))
            let ratio = peak / baseline
            if ratio >= 2.4 {
                if b > a {
                    gainingCount += 1
                } else {
                    losingCount += 1
                }
            }
        }

        guard texturedCount > 0 else {
            return PairwiseFocusShiftMetrics(
                distributionL1Delta: l1,
                centroidShift: centroidShift,
                gainingTileFraction: 0,
                losingTileFraction: 0,
                hasBidirectionalFlip: false
            )
        }

        let gainingFraction = Double(gainingCount) / Double(texturedCount)
        let losingFraction = Double(losingCount) / Double(texturedCount)
        let hasBidirectional = gainingFraction >= 0.16 && losingFraction >= 0.16

        return PairwiseFocusShiftMetrics(
            distributionL1Delta: l1,
            centroidShift: centroidShift,
            gainingTileFraction: gainingFraction,
            losingTileFraction: losingFraction,
            hasBidirectionalFlip: hasBidirectional
        )
    }

    /// Evaluates sequence-wide spatial focus progression across a stationary run of frames.
    ///
    /// Note:
    ///   Requires `maxVal / max(1.0, minVal) >= 2.5` for a textured tile to count toward `modulatedTiles`,
    ///   and requires a slice's peak sharpness to beat the sequence minimum (`max(1.0, minVal)`) by `>= 2.2x`
    ///   to count toward `winCounts` and `distinctWinningFrames`.
    ///
    /// Args:
    ///   profiles: Ordered `TileSharpnessProfile` values for consecutive stationary frames.
    ///
    /// Returns:
    ///   `RunFocusShiftSummary` quantifying winning slice diversity, modulation fraction, L1 deltas, and centroid excursion.
    func analyzeRunFocusShift(profiles: [TileSharpnessProfile]) -> RunFocusShiftSummary {
        guard profiles.count >= 2, let first = profiles.first else {
            return RunFocusShiftSummary(
                distinctWinningFrames: 0,
                modulatedTileFraction: 0,
                meanDistributionDelta: 0,
                maxDistributionDelta: 0,
                maxCentroidExcursion: 0,
                bidirectionalPairCount: 0
            )
        }

        let tileCount = first.tileSharpness.count
        let globalMean = profiles.map(\.meanSharpness).reduce(0, +) / Double(profiles.count)
        let textureFloor = max(12.0, 0.15 * globalMean)

        var texturedTiles = 0
        var modulatedTiles = 0
        var winningTilesTotal = 0
        var winCounts = [Int](repeating: 0, count: profiles.count)

        for tileIdx in 0..<tileCount {
            var minVal = Double.greatestFiniteMagnitude
            var maxVal = 0.0
            var winner = 0

            for (frameIdx, profile) in profiles.enumerated() where tileIdx < profile.tileSharpness.count {
                let v = profile.tileSharpness[tileIdx]
                if v < minVal { minVal = v }
                if v > maxVal {
                    maxVal = v
                    winner = frameIdx
                }
            }

            guard maxVal >= textureFloor else { continue }
            texturedTiles += 1

            let baseline = max(1.0, minVal)
            let ratio = maxVal / baseline
            if ratio >= 2.5 {
                modulatedTiles += 1
            }
            if ratio >= 2.2 {
                winningTilesTotal += 1
                winCounts[winner] += 1
            }
        }

        let modulatedFraction = texturedTiles > 0 ? Double(modulatedTiles) / Double(texturedTiles) : 0.0
        let perFrameShare = min(0.14, 0.45 / Double(profiles.count))
        let significantWinThreshold = max(1, Int((Double(winningTilesTotal) * perFrameShare).rounded(.up)))
        let distinctWinners = winningTilesTotal > 0
            ? winCounts.filter { $0 >= significantWinThreshold }.count
            : 0

        var deltaSum = 0.0
        var maxDelta = 0.0
        var bidirectionalCount = 0
        for i in 0..<(profiles.count - 1) {
            let pair = measurePairwiseFocusShift(from: profiles[i], to: profiles[i + 1])
            deltaSum += pair.distributionL1Delta
            maxDelta = max(maxDelta, pair.distributionL1Delta)
            if pair.hasBidirectionalFlip {
                bidirectionalCount += 1
            }
        }
        let meanDelta = deltaSum / Double(profiles.count - 1)

        var maxExcursion = 0.0
        for i in 0..<profiles.count {
            for j in (i + 1)..<profiles.count {
                let d = hypot(
                    profiles[j].focusCentroidX - profiles[i].focusCentroidX,
                    profiles[j].focusCentroidY - profiles[i].focusCentroidY
                )
                if d > maxExcursion { maxExcursion = d }
            }
        }

        return RunFocusShiftSummary(
            distinctWinningFrames: distinctWinners,
            modulatedTileFraction: modulatedFraction,
            meanDistributionDelta: meanDelta,
            maxDistributionDelta: maxDelta,
            maxCentroidExcursion: maxExcursion,
            bidirectionalPairCount: bidirectionalCount
        )
    }

    // MARK: - Vision FeaturePrint & Pairwise Registration

    /// Computes normalized Vision FeaturePrint distance between two observations on the Revision 2 scale,
    /// falling back to a vectorized `vDSP` spatial luminance descriptor distance if Vision is unavailable.
    func normalizedFeatureDistance(
        from lhs: VNFeaturePrintObservation?,
        to rhs: VNFeaturePrintObservation?,
        fallbackPrevBuffer: WorkingGrayscaleBuffer? = nil,
        fallbackCurrBuffer: WorkingGrayscaleBuffer? = nil
    ) -> Double? {
        if let lhs, let rhs {
            var rawDistance: Float = 0
            if (try? lhs.computeDistance(&rawDistance, to: rhs)) != nil {
                let d = Double(rawDistance)
                if d.isFinite, d >= 0 {
                    // Revision 1 distances range ~0...30; Revision 2 distances range ~0...2.0.
                    if lhs.requestRevision == VNGenerateImageFeaturePrintRequestRevision1 {
                        return d / 16.0
                    }
                    return d
                }
            }
        }

        if let prevBuf = fallbackPrevBuffer, let currBuf = fallbackCurrBuffer {
            return fallbackPerceptualDistance(prev: prevBuf, curr: currBuf)
        }
        return nil
    }

    /// Computes normalized translational displacement `(dx, dy)` between consecutive frames using Vision,
    /// falling back to Accelerate `vDSP` 2D FFT phase correlation if Vision registration fails.
    ///
    /// Downscales inputs consistently to at most 384 px along the longest edge to keep registration
    /// sub-5 ms per frame pair while preserving scale-invariant normalized vectors.
    func computeNormalizedTranslation(
        reference referenceImage: CGImage,
        target targetImage: CGImage,
        fallbackPrevBuffer: WorkingGrayscaleBuffer? = nil,
        fallbackCurrBuffer: WorkingGrayscaleBuffer? = nil
    ) -> CGVector? {
        if let visionVector: CGVector = autoreleasepool(invoking: {
            let refScaled = downscaledRGBImage(referenceImage, maxEdge: 384) ?? referenceImage
            let tgtScaled = downscaledRGBImage(targetImage, maxEdge: 384) ?? targetImage

            let request = VNTranslationalImageRegistrationRequest(targetedCGImage: tgtScaled, options: [:])
            let handler = VNImageRequestHandler(cgImage: refScaled, options: [:])
            if (try? handler.perform([request])) != nil,
               let obs = request.results?.first as? VNImageTranslationAlignmentObservation {
                let w = Double(max(1, refScaled.width))
                let h = Double(max(1, refScaled.height))
                let dx = Double(obs.alignmentTransform.tx) / w
                let dy = Double(obs.alignmentTransform.ty) / h
                if dx.isFinite, dy.isFinite {
                    return CGVector(dx: dx, dy: dy)
                }
            }
            return nil
        }) {
            return visionVector
        }

        if let prevBuf = fallbackPrevBuffer, let currBuf = fallbackCurrBuffer {
            return fallbackPhaseCorrelationTranslation(prev: prevBuf, curr: currBuf)
        }
        return nil
    }

    /// Vectorized `vDSP` spatial luminance descriptor distance calibrated to `[0, 2.0]`.
    private func fallbackPerceptualDistance(
        prev: WorkingGrayscaleBuffer,
        curr: WorkingGrayscaleBuffer
    ) -> Double {
        let grid = 16
        let descA = downsampleDescriptor(prev, grid: grid)
        let descB = downsampleDescriptor(curr, grid: grid)
        guard descA.count == descB.count, !descA.isEmpty else { return 2.0 }

        // Combine zero-mean structural cosine distance with normalized RMS intensity difference.
        var meanA: Float = 0
        var meanB: Float = 0
        let n = vDSP_Length(descA.count)
        vDSP_meanv(descA, 1, &meanA, n)
        vDSP_meanv(descB, 1, &meanB, n)

        var zeroA = [Float](repeating: 0, count: descA.count)
        var zeroB = [Float](repeating: 0, count: descB.count)
        var negMeanA = -meanA
        var negMeanB = -meanB
        vDSP_vsadd(descA, 1, &negMeanA, &zeroA, 1, n)
        vDSP_vsadd(descB, 1, &negMeanB, &zeroB, 1, n)

        var normSqA: Float = 0
        var normSqB: Float = 0
        var dotAB: Float = 0
        vDSP_svesq(zeroA, 1, &normSqA, n)
        vDSP_svesq(zeroB, 1, &normSqB, n)
        vDSP_dotpr(zeroA, 1, zeroB, 1, &dotAB, n)

        let denom = sqrt(Double(normSqA) * Double(normSqB))
        let cosine: Double = denom > 1e-5 ? max(-1.0, min(1.0, Double(dotAB) / denom)) : 1.0
        let structuralDist = sqrt(max(0.0, 2.0 * (1.0 - cosine)))

        var diff = [Float](repeating: 0, count: descA.count)
        vDSP_vsub(descB, 1, descA, 1, &diff, 1, n)
        var sumSqDiff: Float = 0
        vDSP_svesq(diff, 1, &sumSqDiff, n)
        let rmsNorm = sqrt(Double(sumSqDiff) / Double(descA.count)) / 255.0
        let intensityDist = min(2.0, rmsNorm * 3.5)

        return min(2.0, 0.55 * structuralDist + 0.45 * intensityDist)
    }

    private func downsampleDescriptor(_ buffer: WorkingGrayscaleBuffer, grid: Int) -> [Float] {
        let cellW = max(1, buffer.width / grid)
        let cellH = max(1, buffer.height / grid)
        var result = [Float](repeating: 0, count: grid * grid)

        buffer.pixels.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return }
            let spanLen = vDSP_Length(cellW)
            for gy in 0..<grid {
                let y0 = gy * cellH
                let y1 = min(buffer.height, y0 + cellH)
                for gx in 0..<grid {
                    let x0 = gx * cellW
                    var sum: Float = 0
                    for y in y0..<y1 {
                        var rowSum: Float = 0
                        vDSP_sve(base + y * buffer.width + x0, 1, &rowSum, spanLen)
                        sum += rowSum
                    }
                    result[gy * grid + gx] = sum / Float(max(1, (y1 - y0) * cellW))
                }
            }
        }
        return result
    }

    /// 2D FFT phase correlation using Accelerate `vDSP` to estimate normalized translation `(dx, dy)`.
    private func fallbackPhaseCorrelationTranslation(
        prev: WorkingGrayscaleBuffer,
        curr: WorkingGrayscaleBuffer
    ) -> CGVector? {
        let log2N: vDSP_Length = 6 // 64 x 64
        let dim = 1 << Int(log2N)
        let count = dim * dim

        var realA = downsampleDescriptor(prev, grid: dim)
        var realB = downsampleDescriptor(curr, grid: dim)
        guard realA.count == count, realB.count == count else { return nil }

        // Remove DC mean and apply a separable 2D Hann window to suppress wrap-around edges.
        var meanA: Float = 0
        var meanB: Float = 0
        vDSP_meanv(realA, 1, &meanA, vDSP_Length(count))
        vDSP_meanv(realB, 1, &meanB, vDSP_Length(count))
        var negA = -meanA
        var negB = -meanB
        vDSP_vsadd(realA, 1, &negA, &realA, 1, vDSP_Length(count))
        vDSP_vsadd(realB, 1, &negB, &realB, 1, vDSP_Length(count))

        var hann1D = [Float](repeating: 0, count: dim)
        vDSP_hann_window(&hann1D, vDSP_Length(dim), Int32(vDSP_HANN_NORM))
        for y in 0..<dim {
            let wy = hann1D[y]
            let row = y * dim
            for x in 0..<dim {
                let w = wy * hann1D[x]
                realA[row + x] *= w
                realB[row + x] *= w
            }
        }

        guard let fftSetup = vDSP_create_fftsetup(log2N, FFTRadix(kFFTRadix2)) else {
            return nil
        }
        defer { vDSP_destroy_fftsetup(fftSetup) }

        var imagA = [Float](repeating: 0, count: count)
        var imagB = [Float](repeating: 0, count: count)

        realA.withUnsafeMutableBufferPointer { rAPtr in
            imagA.withUnsafeMutableBufferPointer { iAPtr in
                var splitA = DSPSplitComplex(realp: rAPtr.baseAddress!, imagp: iAPtr.baseAddress!)
                vDSP_fft2d_zip(fftSetup, &splitA, 1, 0, log2N, log2N, FFTDirection(FFT_FORWARD))
            }
        }
        realB.withUnsafeMutableBufferPointer { rBPtr in
            imagB.withUnsafeMutableBufferPointer { iBPtr in
                var splitB = DSPSplitComplex(realp: rBPtr.baseAddress!, imagp: iBPtr.baseAddress!)
                vDSP_fft2d_zip(fftSetup, &splitB, 1, 0, log2N, log2N, FFTDirection(FFT_FORWARD))
            }
        }

        // Frequency-weighted cross-power spectrum to lock onto scene structure rather than Nyquist bokeh/texture.
        var crossReal = [Float](repeating: 0, count: count)
        var crossImag = [Float](repeating: 0, count: count)
        let eps: Float = 1e-4
        let sigmaSq = Float(dim * dim) * 0.06
        for y in 0..<dim {
            let fy = y <= dim / 2 ? y : y - dim
            let fy2 = Float(fy * fy)
            let row = y * dim
            for x in 0..<dim {
                let fx = x <= dim / 2 ? x : x - dim
                let r2 = Float(fx * fx) + fy2
                let freqWeight = exp(-r2 / (2.0 * sigmaSq))

                let i = row + x
                let ar = realA[i]
                let ai = imagA[i]
                let br = realB[i]
                let bi = imagB[i]
                let cr = ar * br + ai * bi
                let ci = ai * br - ar * bi
                let mag = hypot(cr, ci) + eps
                crossReal[i] = (cr / mag) * freqWeight
                crossImag[i] = (ci / mag) * freqWeight
            }
        }

        crossReal.withUnsafeMutableBufferPointer { crPtr in
            crossImag.withUnsafeMutableBufferPointer { ciPtr in
                var splitC = DSPSplitComplex(realp: crPtr.baseAddress!, imagp: ciPtr.baseAddress!)
                vDSP_fft2d_zip(fftSetup, &splitC, 1, 0, log2N, log2N, FFTDirection(FFT_INVERSE))
            }
        }

        var peakIdx = 0
        var peakVal = -Float.greatestFiniteMagnitude
        for i in 0..<count where crossReal[i] > peakVal {
            peakVal = crossReal[i]
            peakIdx = i
        }

        let px = peakIdx % dim
        let py = peakIdx / dim

        // Parabolic sub-pixel interpolation around the cyclic correlation peak.
        let xm1 = (px - 1 + dim) % dim
        let xp1 = (px + 1) % dim
        let ym1 = (py - 1 + dim) % dim
        let yp1 = (py + 1) % dim

        let rxL = Double(crossReal[py * dim + xm1])
        let rxC = Double(crossReal[py * dim + px])
        let rxR = Double(crossReal[py * dim + xp1])
        let denomX = rxL - 2.0 * rxC + rxR
        let subX = abs(denomX) > 1e-7 ? max(-0.5, min(0.5, 0.5 * (rxL - rxR) / denomX)) : 0.0

        let ryU = Double(crossReal[ym1 * dim + px])
        let ryD = Double(crossReal[yp1 * dim + px])
        let denomY = ryU - 2.0 * rxC + ryD
        let subY = abs(denomY) > 1e-7 ? max(-0.5, min(0.5, 0.5 * (ryU - ryD) / denomY)) : 0.0

        var signedX = Double(px) + subX
        if signedX > Double(dim / 2) { signedX -= Double(dim) }
        var signedY = Double(py) + subY
        if signedY > Double(dim / 2) { signedY -= Double(dim) }

        // Flip vertical sign to match Vision's bottom-left origin convention (`+dy` = upward shift).
        let candidate = CGVector(dx: signedX / Double(dim), dy: -signedY / Double(dim))

        // Guard against texture aliasing on stationary focus brackets: defocus preserves low-frequency
        // scene luminance, so compare zero-shift vs shifted correlation on a 32x32 low-pass grid.
        if hypot(candidate.dx, candidate.dy) >= 0.04 {
            let lowDim = 32
            let lowPrev = WorkingGrayscaleBuffer(
                width: lowDim,
                height: lowDim,
                pixels: downsampleDescriptor(prev, grid: lowDim)
            )
            let lowCurr = WorkingGrayscaleBuffer(
                width: lowDim,
                height: lowDim,
                pixels: downsampleDescriptor(curr, grid: lowDim)
            )
            let zeroCorr = overlapPearsonCorrelation(prev: lowPrev, curr: lowCurr, shiftX: 0, shiftY: 0)
            let shiftedCorr = verifyOverlapAgreement(
                prevBuffer: lowPrev,
                currBuffer: lowCurr,
                normalizedTranslation: candidate
            )
            if zeroCorr >= 0.92 && zeroCorr >= shiftedCorr - 0.03 {
                return CGVector(dx: 0, dy: 0)
            }
        }
        return candidate
    }

    /// Verifies that the overlapping region implied by a normalized translation has positive intensity agreement.
    ///
    /// Guards against spurious panorama classifications when unrelated frames produce an arbitrary
    /// registration transform.
    func verifyOverlapAgreement(
        prevBuffer: WorkingGrayscaleBuffer,
        currBuffer: WorkingGrayscaleBuffer,
        normalizedTranslation: CGVector
    ) -> Double {
        let w = min(prevBuffer.width, currBuffer.width)
        let h = min(prevBuffer.height, currBuffer.height)
        guard w >= 16, h >= 16 else { return 0 }

        let shiftX = Int((normalizedTranslation.dx * Double(w)).rounded())
        let shiftY = Int((normalizedTranslation.dy * Double(h)).rounded())

        // Vision uses bottom-left origin while raster rows are top-down; check both vertical conventions
        // and take the best overlap Pearson correlation so orientation mismatches never reject true panos.
        let corrTopDown = overlapPearsonCorrelation(
            prev: prevBuffer,
            curr: currBuffer,
            shiftX: -shiftX,
            shiftY: shiftY
        )
        let corrFlipped = overlapPearsonCorrelation(
            prev: prevBuffer,
            curr: currBuffer,
            shiftX: -shiftX,
            shiftY: -shiftY
        )
        return max(corrTopDown, corrFlipped)
    }

    private func overlapPearsonCorrelation(
        prev: WorkingGrayscaleBuffer,
        curr: WorkingGrayscaleBuffer,
        shiftX: Int,
        shiftY: Int
    ) -> Double {
        let w = min(prev.width, curr.width)
        let h = min(prev.height, curr.height)

        let prevXStart = max(0, -shiftX)
        let prevXEnd = min(w, w - shiftX)
        let prevYStart = max(0, -shiftY)
        let prevYEnd = min(h, h - shiftY)

        let overlapW = prevXEnd - prevXStart
        let overlapH = prevYEnd - prevYStart
        guard overlapW >= 8, overlapH >= 8 else { return -1.0 }

        let sampleCount = overlapW * overlapH
        var sumA: Double = 0
        var sumB: Double = 0
        var sumA2: Double = 0
        var sumB2: Double = 0
        var sumAB: Double = 0

        var dotBuf: Float = 0
        var sqABuf: Float = 0
        var sqBBuf: Float = 0
        var meanABuf: Float = 0
        var meanBBuf: Float = 0

        prev.pixels.withUnsafeBufferPointer { pPtr in
            curr.pixels.withUnsafeBufferPointer { cPtr in
                guard let pBase = pPtr.baseAddress, let cBase = cPtr.baseAddress else { return }
                let len = vDSP_Length(overlapW)
                for y in prevYStart..<prevYEnd {
                    let cy = y + shiftY
                    let pRow = pBase + y * prev.width + prevXStart
                    let cRow = cBase + cy * curr.width + (prevXStart + shiftX)

                    vDSP_sve(pRow, 1, &meanABuf, len)
                    vDSP_sve(cRow, 1, &meanBBuf, len)
                    vDSP_svesq(pRow, 1, &sqABuf, len)
                    vDSP_svesq(cRow, 1, &sqBBuf, len)
                    vDSP_dotpr(pRow, 1, cRow, 1, &dotBuf, len)

                    sumA += Double(meanABuf)
                    sumB += Double(meanBBuf)
                    sumA2 += Double(sqABuf)
                    sumB2 += Double(sqBBuf)
                    sumAB += Double(dotBuf)
                }
            }
        }

        let n = Double(sampleCount)
        let cov = sumAB - (sumA * sumB) / n
        let varA = max(0.0, sumA2 - (sumA * sumA) / n)
        let varB = max(0.0, sumB2 - (sumB * sumB) / n)
        let denom = sqrt(varA * varB)
        guard denom > 1e-6 else { return 0.0 }
        return max(-1.0, min(1.0, cov / denom))
    }

    // MARK: - Stage 4 Quality Signals (Exposure Clipping Health & Framing/Aesthetics)

    /// Extracts normalized top-left foreground subject bounds via ANE segmentation when available.
    func extractSubjectBounds(from cgImage: CGImage) -> CGRect? {
        autoreleasepool {
            let request = VNGenerateForegroundInstanceMaskRequest()
            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            guard (try? handler.perform([request])) != nil,
                  let obs = request.results?.first,
                  !obs.allInstances.isEmpty,
                  let maskBuffer = try? obs.generateMaskedImage(
                      ofInstances: obs.allInstances,
                      from: handler,
                      croppedToInstancesExtent: false
                  ) else {
                return nil
            }

            CVPixelBufferLockBaseAddress(maskBuffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(maskBuffer, .readOnly) }

            let w = CVPixelBufferGetWidth(maskBuffer)
            let h = CVPixelBufferGetHeight(maskBuffer)
            let bpr = CVPixelBufferGetBytesPerRow(maskBuffer)
            guard w >= 8, h >= 8,
                  let base = CVPixelBufferGetBaseAddress(maskBuffer)?.assumingMemoryBound(to: UInt8.self) else {
                return nil
            }

            var minX = w
            var minY = h
            var maxX = -1
            var maxY = -1
            let step = max(1, min(w, h) / 128)
            for y in stride(from: 0, to: h, by: step) {
                let row = base + y * bpr
                for x in stride(from: 0, to: w, by: step) where row[x * 4 + 3] > 32 {
                    if x < minX { minX = x }
                    if x > maxX { maxX = x }
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                }
            }

            guard maxX > minX, maxY > minY else { return nil }
            let boxW = Double(maxX - minX) / Double(w)
            let boxH = Double(maxY - minY) / Double(h)
            guard boxW * boxH >= 0.015, boxW * boxH <= 0.95 else { return nil }

            return CGRect(
                x: Double(minX) / Double(w),
                y: Double(minY) / Double(h),
                width: boxW,
                height: boxH
            )
        }
    }

    /// Evaluates exposure clipping health in `[0, 1]` inside the subject ROI (or center 70% fallback).
    ///
    /// Penalizes blown highlights (`>= 248`), crushed shadows (`<= 7`), and severe under/over-exposure.
    func computeExposureHealth(of cgImage: CGImage, subjectBounds: CGRect?) -> Double {
        guard let buffer = makeGrayscaleBuffer(from: cgImage, size: 192) else {
            return 0.5
        }
        let roi = subjectBounds ?? CGRect(x: 0.15, y: 0.15, width: 0.70, height: 0.70)
        let minX = max(0, Int((roi.minX * Double(buffer.width)).rounded(.down)))
        let maxX = min(buffer.width, Int((roi.maxX * Double(buffer.width)).rounded(.up)))
        let minY = max(0, Int((roi.minY * Double(buffer.height)).rounded(.down)))
        let maxY = min(buffer.height, Int((roi.maxY * Double(buffer.height)).rounded(.up)))
        guard maxX > minX, maxY > minY else { return 0.5 }

        var totalPixels = 0
        var blownPixels = 0
        var crushedPixels = 0
        var lumaSum: Double = 0

        for y in minY..<maxY {
            let rowOffset = y * buffer.width
            for x in minX..<maxX {
                let luma = buffer.pixels[rowOffset + x]
                lumaSum += Double(luma)
                if luma >= 248.0 {
                    blownPixels += 1
                } else if luma <= 7.0 {
                    crushedPixels += 1
                }
                totalPixels += 1
            }
        }

        guard totalPixels > 0 else { return 0.5 }
        let blownFraction = Double(blownPixels) / Double(totalPixels)
        let crushedFraction = Double(crushedPixels) / Double(totalPixels)
        let meanLuma = lumaSum / Double(totalPixels)

        // Allow small specular highlights (<=2%) and deep shadows (<=4%) without harsh penalty.
        let blownPenalty = min(1.0, max(0.0, blownFraction - 0.02) * 3.5)
        let crushedPenalty = min(1.0, max(0.0, crushedFraction - 0.04) * 2.5)

        let exposureDriftPenalty: Double
        if meanLuma < 36.0 {
            exposureDriftPenalty = min(1.0, (36.0 - meanLuma) / 36.0)
        } else if meanLuma > 220.0 {
            exposureDriftPenalty = min(1.0, (meanLuma - 220.0) / 35.0)
        } else {
            exposureDriftPenalty = 0.0
        }

        let health = 1.0 - (0.60 * blownPenalty + 0.25 * crushedPenalty + 0.15 * exposureDriftPenalty)
        return max(0.0, min(1.0, health))
    }

    /// Evaluates framing and aesthetics in `[0, 1]` using Apple Vision's macOS 15 aesthetics model
    /// combined with center-weighted composition and edge-clipping health.
    func computeFramingAndAestheticsScore(
        of cgImage: CGImage,
        subjectBounds: CGRect?
    ) async -> Double {
        let framingHealth = computeFramingHealth(of: cgImage, subjectBounds: subjectBounds)

        if #available(macOS 15.0, *) {
            do {
                let request = CalculateImageAestheticsScoresRequest()
                let observation = try await request.perform(on: cgImage)
                var aesthetics01 = max(0.0, min(1.0, (Double(observation.overallScore) + 1.0) * 0.5))
                if observation.isUtility {
                    aesthetics01 *= 0.65
                }
                return max(0.0, min(1.0, 0.65 * aesthetics01 + 0.35 * framingHealth))
            } catch {
                // Gracefully fall back to composition health if aesthetics model is unavailable.
                return framingHealth
            }
        }
        return framingHealth
    }

    private func computeFramingHealth(of cgImage: CGImage, subjectBounds: CGRect?) -> Double {
        if let rect = subjectBounds {
            // Penalize clipped subject limbs/wings touching the frame boundary.
            var clippedEdges = 0
            if rect.minX <= 0.015 { clippedEdges += 1 }
            if rect.maxX >= 0.985 { clippedEdges += 1 }
            if rect.minY <= 0.015 { clippedEdges += 1 }
            if rect.maxY >= 0.985 { clippedEdges += 1 }
            let edgePenalty = min(0.60, Double(clippedEdges) * 0.20)

            // Reward subject centered within the comfortable middle zone (including rule-of-thirds points).
            let dx = abs(rect.midX - 0.5)
            let dy = abs(rect.midY - 0.5)
            let centerDist = hypot(dx, dy)
            let centeringScore = max(0.0, 1.0 - max(0.0, centerDist - 0.18) * 1.8)

            // Reward reasonable subject occupancy (not tiny speck, not overly cramped).
            let area = rect.width * rect.height
            let occupancyScore: Double
            if area < 0.03 {
                occupancyScore = area / 0.03
            } else if area > 0.80 {
                occupancyScore = max(0.2, 1.0 - (area - 0.80) * 2.5)
            } else {
                occupancyScore = 1.0
            }

            return max(0.0, min(1.0, (0.55 * centeringScore + 0.45 * occupancyScore) - edgePenalty))
        }

        // Center-weighted composition fallback: compare inner 50% detail energy against full-frame energy.
        guard let buffer = makeGrayscaleBuffer(from: cgImage, size: 128) else { return 0.5 }
        let profile = computeTileSharpnessProfile(from: buffer, gridSize: 8)
        var centerEnergy = 0.0
        var totalEnergy = 0.0
        for ty in 0..<8 {
            for tx in 0..<8 {
                let s = profile.tileSharpness[ty * 8 + tx]
                totalEnergy += s
                if (2...5).contains(tx) && (2...5).contains(ty) {
                    centerEnergy += s
                }
            }
        }
        guard totalEnergy > 1e-6 else { return 0.5 }
        // In a uniform image center 4x4 of 8x8 holds 25% of energy; well-framed subjects concentrate more centrally.
        let ratio = centerEnergy / totalEnergy
        return max(0.0, min(1.0, ratio / 0.55))
    }

    private func downscaledRGBImage(_ cgImage: CGImage, maxEdge: Int) -> CGImage? {
        let w = cgImage.width
        let h = cgImage.height
        let longest = max(w, h)
        guard longest > maxEdge, w > 0, h > 0 else { return cgImage }

        let scale = Double(maxEdge) / Double(longest)
        let targetW = max(8, Int((Double(w) * scale).rounded()))
        let targetH = max(8, Int((Double(h) * scale).rounded()))
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: targetW,
            height: targetH,
            bitsPerComponent: 8,
            bytesPerRow: targetW * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        ctx.interpolationQuality = .medium
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
        return ctx.makeImage()
    }
}
