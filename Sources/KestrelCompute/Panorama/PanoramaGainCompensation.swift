import Accelerate
import Foundation
import simd

/// Joint photometric solution containing per-frame linear `(R, G, B)` gains and shared
/// radial lens vignetting falloff parameters `V(r) = 1 + c1 * r^2 + c2 * r^4`.
internal struct PanoramaGainSolution: Sendable {
    /// Per-frame `(R, G, B)` linear gain vectors clamped to `[0.55, 1.85]`.
    let frameGains: [SIMD3<Float>]
    /// Shared smooth radial lens vignetting parameters (clamped so `1 / V(r) ∈ [0.80, 1.45]`).
    let vignette: PanoramaVignetteParams
}

/// Photometric exposure, white-balance, and radial lens vignetting equalizer.
///
/// Jointly estimates a shared smooth radial lens vignetting falloff `V(r) = 1 + c1 * r^2 + c2 * r^4`
/// (with `r` normalized to `[0, 1]` from frame center to corner) together with per-frame, per-channel
/// `(R, G, B)` linear gain scalars across overlap zones, eliminating both step transitions and
/// periodic "venetian blind" sky bands caused by wide-open lens vignetting.
internal enum PanoramaGainCompensator {
    private struct OverlapPairSample {
        let frameA: Int
        let frameB: Int
        let rgbA: SIMD3<Double>
        let rgbB: SIMD3<Double>
        let r2A: Double
        let r2B: Double
    }

    /// Jointly solves per-frame `(R, G, B)` linear gains and shared radial vignetting parameters.
    ///
    /// Samples overlapping pixels in linear light at a fast working grid, discards clipped highlights,
    /// crushed shadows, and moving-subject outliers, and alternates regularized least-squares updates
    /// for `(g_R, g_G, g_B)` and `(c1, c2)`.
    ///
    /// Args:
    ///   proxies: Downscaled linear RGBA frames matching `layout.frames`.
    ///   layout: Resolved panorama canvas geometry.
    ///
    /// Returns:
    ///   A `PanoramaGainSolution` with clamped per-frame gains and radial vignetting parameters.
    static func computeJointGainsAndVignette(
        proxies: [PanoramaLinearImage],
        layout: PanoramaCanvasLayout
    ) -> PanoramaGainSolution {
        let count = layout.frames.count
        let identityGains = [SIMD3<Float>](repeating: SIMD3<Float>(1, 1, 1), count: count)
        guard count >= 2, proxies.count == count else {
            return PanoramaGainSolution(frameGains: identityGains, vignette: .identity)
        }

        // Sample across a fast coarse grid covering the projected canvas (~480 px longest edge).
        let longest = max(layout.canvasWidth, layout.canvasHeight)
        let sampleScale = longest > 480 ? 480.0 / Double(longest) : 1.0
        let gridW = max(16, Int((Double(layout.canvasWidth) * sampleScale).rounded()))
        let gridH = max(16, Int((Double(layout.canvasHeight) * sampleScale).rounded()))
        let stepX = Double(layout.canvasWidth) / Double(gridW)
        let stepY = Double(layout.canvasHeight) / Double(gridH)

        // Precompute inverse half-diagonal squared for normalized isotropic radius `r^2 ∈ [0, 1]`.
        let invHalfDiagSq: [Double] = layout.frames.map { frame in
            let hw = Double(frame.sourceWidth) * 0.5
            let hh = Double(frame.sourceHeight) * 0.5
            return 1.0 / max(1.0, hw * hw + hh * hh)
        }

        var pairSamples: [OverlapPairSample] = []
        pairSamples.reserveCapacity(gridW * gridH / 2)

        var activeIndices: [Int] = []
        var activeColors: [SIMD3<Double>] = []
        var activeR2: [Double] = []
        activeIndices.reserveCapacity(count)
        activeColors.reserveCapacity(count)
        activeR2.reserveCapacity(count)

        for gy in 0..<gridH {
            let cy = (Double(gy) + 0.5) * stepY
            for gx in 0..<gridW {
                let cx = (Double(gx) + 0.5) * stepX
                activeIndices.removeAll(keepingCapacity: true)
                activeColors.removeAll(keepingCapacity: true)
                activeR2.removeAll(keepingCapacity: true)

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

                    // Exclude clipped highlights and near-black shadow noise from photometric estimation.
                    let luma = 0.2126 * sample.x + 0.7152 * sample.y + 0.0722 * sample.z
                    guard luma > 0.015 && luma < 0.94 else { continue }
                    guard max(sample.x, max(sample.y, sample.z)) < 0.97 else { continue }

                    let dx = srcPt.x - Double(frame.sourceWidth) * 0.5
                    let dy = srcPt.y - Double(frame.sourceHeight) * 0.5
                    let r2 = min(1.0, max(0.0, (dx * dx + dy * dy) * invHalfDiagSq[i]))

                    activeIndices.append(i)
                    activeColors.append(SIMD3<Double>(Double(sample.x), Double(sample.y), Double(sample.z)))
                    activeR2.append(r2)
                }

                let m = activeIndices.count
                guard m >= 2 else { continue }
                for a in 0..<m {
                    let fi = activeIndices[a]
                    let ci = activeColors[a]
                    let r2i = activeR2[a]
                    for b in (a + 1)..<m {
                        let fj = activeIndices[b]
                        let cj = activeColors[b]
                        let r2j = activeR2[b]

                        // Skip extreme outliers (e.g., moving bird or foreground branch mismatch).
                        let diff = simd_length(ci - cj)
                        let refMag = max(0.08, 0.5 * (simd_length(ci) + simd_length(cj)))
                        guard diff / refMag < 0.75 else { continue }

                        pairSamples.append(OverlapPairSample(
                            frameA: fi,
                            frameB: fj,
                            rgbA: ci,
                            rgbB: cj,
                            r2A: r2i,
                            r2B: r2j
                        ))
                    }
                }
            }
        }

        guard !pairSamples.isEmpty else {
            return PanoramaGainSolution(frameGains: identityGains, vignette: .identity)
        }

        // Alternating joint estimation: (1) per-frame RGB gains, (2) shared radial vignette V(r).
        var vignette = PanoramaVignetteParams.identity
        var frameGains = identityGains

        for iter in 0..<3 {
            frameGains = solveRGBGains(frameCount: count, samples: pairSamples, vignette: vignette)
            if iter < 2 {
                vignette = solveRadialVignette(samples: pairSamples, frameGains: frameGains)
            }
        }

        return PanoramaGainSolution(frameGains: frameGains, vignette: vignette)
    }

    /// Legacy convenience wrapper returning only per-frame linear RGB gains.
    ///
    /// Args:
    ///   proxies: Downscaled linear RGBA frames matching `layout.frames`.
    ///   layout: Resolved panorama canvas geometry.
    ///
    /// Returns:
    ///   Array of `(R, G, B)` linear gain vectors clamped to `[0.55, 1.85]`.
    static func computeLinearGains(
        proxies: [PanoramaLinearImage],
        layout: PanoramaCanvasLayout
    ) -> [SIMD3<Float>] {
        computeJointGainsAndVignette(proxies: proxies, layout: layout).frameGains
    }

    // MARK: - Alternating Solvers

    private static func solveRGBGains(
        frameCount count: Int,
        samples: [OverlapPairSample],
        vignette: PanoramaVignetteParams
    ) -> [SIMD3<Float>] {
        var overlapCount = [Double](repeating: 0, count: count * count)
        var sumR = [Double](repeating: 0, count: count * count)
        var sumG = [Double](repeating: 0, count: count * count)
        var sumB = [Double](repeating: 0, count: count * count)

        for s in samples {
            let invVA = Double(vignette.inverseGain(rSquared: Float(s.r2A)))
            let invVB = Double(vignette.inverseGain(rSquared: Float(s.r2B)))
            let ci = s.rgbA * invVA
            let cj = s.rgbB * invVB

            let ij = s.frameA * count + s.frameB
            let ji = s.frameB * count + s.frameA
            overlapCount[ij] += 1
            overlapCount[ji] += 1
            sumR[ij] += ci.x
            sumG[ij] += ci.y
            sumB[ij] += ci.z
            sumR[ji] += cj.x
            sumG[ji] += cj.y
            sumB[ji] += cj.z
        }

        let gainsR = solveChannelGains(frameCount: count, overlapCount: overlapCount, channelSums: sumR)
        let gainsG = solveChannelGains(frameCount: count, overlapCount: overlapCount, channelSums: sumG)
        let gainsB = solveChannelGains(frameCount: count, overlapCount: overlapCount, channelSums: sumB)

        var results = [SIMD3<Float>](repeating: SIMD3<Float>(1, 1, 1), count: count)
        for i in 0..<count {
            results[i] = SIMD3<Float>(Float(gainsR[i]), Float(gainsG[i]), Float(gainsB[i]))
        }
        return results
    }

    /// Estimates shared smooth radial vignetting `V(r) = 1 + c1 * r^2 + c2 * r^4` from asymmetric
    /// overlap luminance ratios `L_a / V(r_a) ≈ L_b / V(r_b)`, conservatively regularized and clamped
    /// so `1 / V(r) ∈ [0.80, 1.45]` everywhere on `[0, 1]`.
    private static func solveRadialVignette(
        samples: [OverlapPairSample],
        frameGains: [SIMD3<Float>]
    ) -> PanoramaVignetteParams {
        // Linear cross-multiplied equation per pair:
        // (L_a * r_b^2 - L_b * r_a^2) * c1 + (L_a * r_b^4 - L_b * r_a^4) * c2 = L_b - L_a
        var a00 = 0.0
        var a01 = 0.0
        var a11 = 0.0
        var b0 = 0.0
        var b1 = 0.0
        var usedCount = 0

        for s in samples {
            let dr2 = abs(s.r2A - s.r2B)
            guard dr2 > 0.04 else { continue }

            let ga = frameGains[s.frameA]
            let gb = frameGains[s.frameB]
            let la = 0.2126 * (s.rgbA.x * Double(ga.x))
                + 0.7152 * (s.rgbA.y * Double(ga.y))
                + 0.0722 * (s.rgbA.z * Double(ga.z))
            let lb = 0.2126 * (s.rgbB.x * Double(gb.x))
                + 0.7152 * (s.rgbB.y * Double(gb.y))
                + 0.0722 * (s.rgbB.z * Double(gb.z))

            let avgL = 0.5 * (la + lb)
            guard avgL > 0.04 && avgL < 0.90 else { continue }
            let relDiff = abs(la - lb) / avgL
            guard relDiff < 0.45 else { continue }

            // Huber-like robustness weight normalized by luminance scale so midtones & skies weigh evenly.
            let invScale = 1.0 / max(avgL, 0.08)
            let r2a = s.r2A
            let r2b = s.r2B
            let r4a = r2a * r2a
            let r4b = r2b * r2b

            let k1 = (la * r2b - lb * r2a) * invScale
            let k2 = (la * r4b - lb * r4a) * invScale
            let rhs = (lb - la) * invScale
            let w = (relDiff <= 0.12) ? 1.0 : (0.12 / relDiff)

            a00 += w * k1 * k1
            a01 += w * k1 * k2
            a11 += w * k2 * k2
            b0 += w * k1 * rhs
            b1 += w * k2 * rhs
            usedCount += 1
        }

        // Require sufficient radial diversity across overlaps before adjusting vignetting.
        guard usedCount >= 80 else {
            return .identity
        }

        // Conservative Tikhonov prior toward (c1 = 0, c2 = 0) prevents hallucinating vignetting on flat lenses.
        let priorC1 = max(25.0, Double(usedCount) * 0.015)
        let priorC2 = max(90.0, Double(usedCount) * 0.060)
        a00 += priorC1
        a11 += priorC2

        let det = a00 * a11 - a01 * a01
        guard det > 1e-10 else {
            return .identity
        }

        var c1 = (a11 * b0 - a01 * b1) / det
        var c2 = (-a01 * b0 + a00 * b1) / det
        guard c1.isFinite, c2.isFinite else {
            return .identity
        }

        // Clamp coefficients conservatively and scale down proportionally if any r ∈ [0, 1] leaves 1/V(r) ∈ [0.80, 1.45].
        c1 = max(-0.45, min(0.20, c1))
        c2 = max(-0.25, min(0.25, c2))

        // Verify monotonicity/safety envelope: V(r) ∈ [1/1.45, 1/0.80] = [0.6897, 1.25].
        var scaleDown = 1.0
        for step in 1...10 {
            let r2 = Double(step) * 0.1
            let deltaV = c1 * r2 + c2 * (r2 * r2)
            if 1.0 + deltaV < 0.695 && deltaV < -1e-6 {
                scaleDown = min(scaleDown, -0.305 / deltaV)
            } else if 1.0 + deltaV > 1.245 && deltaV > 1e-6 {
                scaleDown = min(scaleDown, 0.245 / deltaV)
            }
        }
        c1 *= scaleDown
        c2 *= scaleDown

        return PanoramaVignetteParams(c1: Float(c1), c2: Float(c2))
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
