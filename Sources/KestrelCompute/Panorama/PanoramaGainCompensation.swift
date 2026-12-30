import Accelerate
import Foundation
import simd

/// Photometric exposure and white-balance gain equalizer (Brown & Lowe regularized linear least squares).
///
/// Computes per-frame, per-channel `(R, G, B)` linear gain scalars across overlap zones so
/// aperture-priority sweeps across bright skies show zero step transitions.
internal enum PanoramaGainCompensator {
    /// Solves global linear `(R, G, B)` gain scalars for every frame in the panorama.
    ///
    /// Samples overlapping pixels in linear light at a fast working grid, discards clipped highlights
    /// and crushed shadows, and solves the symmetric positive-definite least-squares system
    /// independently for each color channel.
    ///
    /// Args:
    ///   proxies: Downscaled linear RGBA frames matching `layout.frames`.
    ///   layout: Resolved panorama canvas geometry.
    ///
    /// Returns:
    ///   Array of `(R, G, B)` linear gain vectors clamped to a safe photographic range `[0.55, 1.85]`.
    static func computeLinearGains(
        proxies: [PanoramaLinearImage],
        layout: PanoramaCanvasLayout
    ) -> [SIMD3<Float>] {
        let count = layout.frames.count
        let identityGains = [SIMD3<Float>](repeating: SIMD3<Float>(1, 1, 1), count: count)
        guard count >= 2, proxies.count == count else {
            return identityGains
        }

        // Sample across a fast coarse grid covering the projected canvas (~480 px longest edge).
        let longest = max(layout.canvasWidth, layout.canvasHeight)
        let sampleScale = longest > 480 ? 480.0 / Double(longest) : 1.0
        let gridW = max(16, Int((Double(layout.canvasWidth) * sampleScale).rounded()))
        let gridH = max(16, Int((Double(layout.canvasHeight) * sampleScale).rounded()))
        let stepX = Double(layout.canvasWidth) / Double(gridW)
        let stepY = Double(layout.canvasHeight) / Double(gridH)

        // Pairwise overlap accumulators: sumI_ij[i*count + j] holds sum of frame i's linear RGB in overlap(i, j).
        var overlapCount = [Double](repeating: 0, count: count * count)
        var sumR = [Double](repeating: 0, count: count * count)
        var sumG = [Double](repeating: 0, count: count * count)
        var sumB = [Double](repeating: 0, count: count * count)

        // Per-pixel scratch storing valid frame samples at current grid point.
        var activeIndices: [Int] = []
        var activeColors: [SIMD3<Double>] = []
        activeIndices.reserveCapacity(count)
        activeColors.reserveCapacity(count)

        for gy in 0..<gridH {
            let cy = (Double(gy) + 0.5) * stepY
            for gx in 0..<gridW {
                let cx = (Double(gx) + 0.5) * stepX
                activeIndices.removeAll(keepingCapacity: true)
                activeColors.removeAll(keepingCapacity: true)

                for i in 0..<count {
                    let frame = layout.frames[i]
                    guard cx >= frame.canvasBounds.minX, cx <= frame.canvasBounds.maxX,
                          cy >= frame.canvasBounds.minY, cy <= frame.canvasBounds.maxY else {
                        continue
                    }
                    guard let srcPt = PanoramaProjectionSolver.inverseProjectToSource(
                        canvasX: cx, canvasY: cy, frame: frame, layout: layout
                    ) else {
                        continue
                    }
                    let proxy = proxies[i]
                    let px = srcPt.x * (Double(proxy.width) / Double(max(frame.sourceWidth, 1)))
                    let py = srcPt.y * (Double(proxy.height) / Double(max(frame.sourceHeight, 1)))
                    let sample = proxy.sampleBilinear(x: px, y: py)
                    guard sample.w > 0.5 else { continue }

                    // Exclude clipped highlights and near-black shadow noise from gain estimation.
                    let luma = 0.2126 * sample.x + 0.7152 * sample.y + 0.0722 * sample.z
                    guard luma > 0.015 && luma < 0.94 else { continue }
                    guard max(sample.x, max(sample.y, sample.z)) < 0.97 else { continue }

                    activeIndices.append(i)
                    activeColors.append(SIMD3<Double>(Double(sample.x), Double(sample.y), Double(sample.z)))
                }

                let m = activeIndices.count
                guard m >= 2 else { continue }
                for a in 0..<m {
                    let fi = activeIndices[a]
                    let ci = activeColors[a]
                    for b in (a + 1)..<m {
                        let fj = activeIndices[b]
                        let cj = activeColors[b]

                        // Skip extreme outliers (e.g., moving bird or foreground branch mismatch).
                        let diff = simd_length(ci - cj)
                        let refMag = max(0.08, 0.5 * (simd_length(ci) + simd_length(cj)))
                        guard diff / refMag < 0.75 else { continue }

                        let ij = fi * count + fj
                        let ji = fj * count + fi
                        overlapCount[ij] += 1
                        overlapCount[ji] += 1
                        sumR[ij] += ci.x
                        sumG[ij] += ci.y
                        sumB[ij] += ci.z
                        sumR[ji] += cj.x
                        sumG[ji] += cj.y
                        sumB[ji] += cj.z
                    }
                }
            }
        }

        // Solve regularized least-squares system independently for R, G, and B channels.
        let gainsR = solveChannelGains(frameCount: count, overlapCount: overlapCount, channelSums: sumR)
        let gainsG = solveChannelGains(frameCount: count, overlapCount: overlapCount, channelSums: sumG)
        let gainsB = solveChannelGains(frameCount: count, overlapCount: overlapCount, channelSums: sumB)

        var results = [SIMD3<Float>](repeating: SIMD3<Float>(1, 1, 1), count: count)
        for i in 0..<count {
            results[i] = SIMD3<Float>(Float(gainsR[i]), Float(gainsG[i]), Float(gainsB[i]))
        }
        return results
    }

    private static func solveChannelGains(
        frameCount n: Int,
        overlapCount: [Double],
        channelSums: [Double]
    ) -> [Double] {
        // Brown & Lowe prior weights: sigma_N = 0.04 (linear), sigma_g = 0.14.
        let invSigmaNSq = 1.0 / (0.04 * 0.04)
        let invSigmaGSq = 1.0 / (0.14 * 0.14)

        var a = [Double](repeating: 0, count: n * n)
        var b = [Double](repeating: 0, count: n)

        for i in 0..<n {
            var totalN = 0.0
            for j in 0..<n where j != i {
                let nij = overlapCount[i * n + j]
                guard nij >= 8.0 else { continue }
                let meanI = channelSums[i * n + j] / nij
                let meanJ = channelSums[j * n + i] / nij
                guard meanI > 1e-4, meanJ > 1e-4 else { continue }

                totalN += nij
                a[i * n + i] += nij * invSigmaNSq * (meanI * meanI)
                a[i * n + j] -= nij * invSigmaNSq * (meanI * meanJ)
            }
            // Regularization pulls average gain smoothly toward 1.0 (anchor-neutral brightness).
            let priorWeight = max(1.0, totalN) * invSigmaGSq
            a[i * n + i] += priorWeight
            b[i] = priorWeight
        }

        guard var solved = PanoramaRegistrationEngine.solveLinearSystem(matrix: a, rhs: b, dimension: n) else {
            return [Double](repeating: 1.0, count: n)
        }

        // Normalize geometric mean gain to 1.0 so global exposure stays faithful to the capture.
        let safeSolved = solved.map { max(0.55, min(1.85, $0)) }
        let logSum = safeSolved.reduce(0.0) { $0 + log($1) }
        let geoMean = exp(logSum / Double(n))
        let normFactor = geoMean > 1e-4 ? (1.0 / geoMean) : 1.0

        for i in 0..<n {
            solved[i] = max(0.55, min(1.85, safeSolved[i] * normFactor))
        }
        return solved
    }
}
