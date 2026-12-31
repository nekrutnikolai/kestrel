import Accelerate
import CoreGraphics
import Foundation
import simd
import Vision

/// Pairwise registration measurement mapping frame `fromIndex` into frame `toIndex` in full-resolution pixel space.
internal struct PairwiseRegistration: Sendable {
    let fromIndex: Int
    let toIndex: Int
    /// Projective homography `H` such that `p_to ~ H * p_from` in full-resolution pixel coordinates.
    let homography: simd_double3x3
    /// Estimated translation `(dx, dy)` of `fromIndex` center into `toIndex` coordinates (full-res pixels).
    let translation: SIMD2<Double>
    /// Estimated in-plane rotation in radians from `fromIndex` to `toIndex`.
    let rotationRadians: Double
    /// Estimated isotropic scale ratio from `fromIndex` to `toIndex`.
    let scale: Double
    /// Normalized cross-correlation overlap quality in `[-1, 1]`.
    let nccScore: Double
    /// Estimated fractional overlap area in `[0, 1]`.
    let overlapRatio: Double
    /// Number of RANSAC inlier correspondences supporting the refined model.
    let inlierCount: Int
    /// Matched RANSAC inlier feature pairs in full-resolution source pixel coordinates.
    let inlierMatches: [PanoramaFeatureMatch]
}

/// Global registration output before final projection selection.
internal struct GlobalRegistrationResult: Sendable {
    /// Center anchor frame index (`frameCount / 2`).
    let anchorIndex: Int
    /// Global planar homographies mapping each frame `i` into the anchor frame's coordinate space.
    let homographiesToAnchor: [simd_double3x3]
    /// Globally leveled center positions `(x, y)` of each frame in anchor pixel coordinates.
    let globalCenters: [SIMD2<Double>]
    /// Per-frame cumulative local roll angles in radians relative to anchor.
    let localRollsRadians: [Double]
    /// Estimated global horizon drift angle (radians) detected along horizontal sweeps for automatic leveling.
    let autoLevelRadians: Double
    /// Whether the frame layout forms a 2D multi-row grid rather than a single-row sweep.
    let isMultiRowGrid: Bool
    /// Pairwise registration edges retained during global bundle solving (consecutive + cross-row loop closures).
    let pairwiseEdges: [PairwiseRegistration]

    /// Total number of matched RANSAC inlier feature correspondences across all retained edges.
    var totalMatchedFeatureCount: Int {
        pairwiseEdges.reduce(0) { $0 + $1.inlierMatches.count }
    }
}

/// Multi-stage panorama registration engine combining Apple `Vision` homography/translation
/// registration, Shi-Tomasi/Harris corner + ZNCC patch RANSAC refinement, and `Accelerate`
/// global drift/bundle leveling.
internal enum PanoramaRegistrationEngine {
    /// Downscaled luminance proxy image used during registration.
    struct GrayscaleProxy: Sendable {
        let width: Int
        let height: Int
        let scaleFromSource: Double
        let sourceWidth: Int
        let sourceHeight: Int
        let pixels: [Float] // [0, 1] luminance
        let cgImage: CGImage
    }

    /// Registers an ordered sequence of panorama frames with pairwise Vision + RANSAC refinement
    /// and global least-squares drift correction.
    ///
    /// Args:
    ///   images: Decoded `CGImage` frames in sweep order.
    ///   onPairProgress: Optional progress callback reporting `[0, 1]` completion across registration.
    ///
    /// Returns:
    ///   A `GlobalRegistrationResult` with anchor-referenced homographies, leveled centers, and drift angle.
    ///
    /// Throws:
    ///   `CancellationError` if the parent task is cancelled, or `PanoramaError.registrationFailed`.
    static func registerFrames(
        _ images: [CGImage],
        onPairProgress: (Double) -> Void = { _ in }
    ) throws -> GlobalRegistrationResult {
        try Task.checkCancellation()
        let count = images.count
        guard count >= 2 else {
            throw PanoramaError.insufficientFrames
        }

        // 1. Build downscaled luminance proxies (max 512 px edge for fast Vision + patch RANSAC).
        let proxies: [GrayscaleProxy] = try images.enumerated().map { idx, cg in
            try Task.checkCancellation()
            guard let proxy = makeGrayscaleProxy(from: cg, maxDimension: 512) else {
                throw PanoramaError.registrationFailed("Unable to rasterize proxy for frame \(idx).")
            }
            return proxy
        }

        // 2. Register consecutive pairs (i+1 -> i).
        var edges: [PairwiseRegistration] = []
        edges.reserveCapacity(count * 2)

        for i in 0..<(count - 1) {
            try Task.checkCancellation()
            let reg = try registerPair(
                from: proxies[i + 1],
                fromIndex: i + 1,
                to: proxies[i],
                toIndex: i,
                enforceQualityGate: true
            )
            edges.append(reg)
            onPairProgress(Double(i + 1) / Double(count))
        }

        // 3. Chain initial positions to detect potential 2D multi-row overlaps and add cross-row loop edges.
        let anchorIndex = count / 2
        var initialCenters = [SIMD2<Double>](repeating: .zero, count: count)
        var initialRolls = [Double](repeating: 0.0, count: count)

        for i in 0..<(count - 1) {
            let e = edges[i]
            initialCenters[i + 1] = initialCenters[i] + e.translation
            initialRolls[i + 1] = initialRolls[i] + e.rotationRadians
        }
        let anchorShift = initialCenters[anchorIndex]
        for i in 0..<count {
            initialCenters[i] -= anchorShift
        }

        // Check non-adjacent pairs that lie within 0.90 frame widths/heights for 2D grid loop closure.
        let refW = Double(proxies[anchorIndex].sourceWidth)
        let refH = Double(proxies[anchorIndex].sourceHeight)
        if count >= 4 {
            for i in 0..<(count - 2) {
                for j in (i + 2)..<count {
                    try Task.checkCancellation()
                    let delta = initialCenters[j] - initialCenters[i]
                    if abs(delta.x) < refW * 0.90 && abs(delta.y) < refH * 0.90 {
                        if let loopReg = try? registerPair(
                            from: proxies[j],
                            fromIndex: j,
                            to: proxies[i],
                            toIndex: i,
                            enforceQualityGate: false
                        ),
                           loopReg.inlierCount >= 8,
                           loopReg.nccScore >= 0.62,
                           loopReg.overlapRatio >= 0.15,
                           simd_length(loopReg.translation - delta) <= max(refW, refH) * 0.28 {
                            edges.append(loopReg)
                        }
                    }
                }
            }
        }

        // 4. Global least-squares bundle leveling over all pairwise edges (Accelerate-backed).
        let (solvedCenters, solvedRolls) = solveGlobalOffsets(
            frameCount: count,
            anchorIndex: anchorIndex,
            edges: edges
        )

        // 5. Build anchor-referenced planar homographies along a confidence-weighted Maximum Spanning Tree
        //    rooted at `anchorIndex` so multi-row grids leverage high-overlap cross-row edges too.
        var homographies = buildSpanningTreeHomographies(
            frameCount: count,
            anchorIndex: anchorIndex,
            edges: edges
        )

        // Blend global bundle translation correction into homographies when loop edges refined drift.
        for i in 0..<count where i != anchorIndex {
            let srcCenter = SIMD3<Double>(
                Double(proxies[i].sourceWidth) * 0.5,
                Double(proxies[i].sourceHeight) * 0.5,
                1.0
            )
            let mapped = homographies[i] * srcCenter
            if abs(mapped.z) > 1e-6 {
                let currentCenter = SIMD2<Double>(mapped.x / mapped.z, mapped.y / mapped.z)
                let anchorCenter = SIMD2<Double>(refW * 0.5, refH * 0.5)
                let targetCenter = anchorCenter + solvedCenters[i]
                let drift = targetCenter - currentCenter
                if simd_length(drift) > 0.5 && simd_length(drift) < max(refW, refH) * 0.25 {
                    let shiftM = translationMatrix(dx: drift.x, dy: drift.y)
                    homographies[i] = shiftM * homographies[i]
                }
            }
        }

        // 6. Detect sweep geometry (single-row horizontal/diagonal vs genuine 2D multi-row grid)
        //    using vertical spread ORTHOGONAL to the linear sweep trajectory (`y - slope * x`)
        //    so a 12-frame single-row sweep with >55% cumulative vertical pitch drift is never
        //    misclassified as a 2D multi-row grid.
        let xs = solvedCenters.map(\.x)
        let ys = solvedCenters.map(\.y)
        let spanX = (xs.max() ?? 0) - (xs.min() ?? 0)
        let spanY = (ys.max() ?? 0) - (ys.min() ?? 0)
        let orthoSpanY: Double = {
            guard count >= 4, spanX > 1.0 else { return spanY }
            let meanX = xs.reduce(0, +) / Double(count)
            let meanY = ys.reduce(0, +) / Double(count)
            var sxx = 0.0
            var sxy = 0.0
            for idx in 0..<count {
                let dx = xs[idx] - meanX
                let dy = ys[idx] - meanY
                sxx += dx * dx
                sxy += dx * dy
            }
            guard sxx > 1.0 else { return spanY }
            let slope = sxy / sxx
            var minResid = Double.greatestFiniteMagnitude
            var maxResid = -Double.greatestFiniteMagnitude
            for idx in 0..<count {
                let resid = (ys[idx] - meanY) - slope * (xs[idx] - meanX)
                minResid = min(minResid, resid)
                maxResid = max(maxResid, resid)
            }
            return maxResid - minResid
        }()
        let isMultiRowGrid = (spanY > refH * 0.55)
            && (orthoSpanY > refH * 0.45)
            && (spanX > refW * 0.55)
            && (count >= 4)

        var autoLevelRadians = 0.0
        if !isMultiRowGrid && spanX > refW * 0.35 && count >= 2 {
            // Fit linear drift trend y = slope * x + intercept via vDSP dot products.
            autoLevelRadians = computeHorizontalDriftAngle(centers: solvedCenters)
        }

        onPairProgress(1.0)

        return GlobalRegistrationResult(
            anchorIndex: anchorIndex,
            homographiesToAnchor: homographies,
            globalCenters: solvedCenters,
            localRollsRadians: solvedRolls,
            autoLevelRadians: autoLevelRadians,
            isMultiRowGrid: isMultiRowGrid,
            pairwiseEdges: edges
        )
    }

    /// Refines pairwise translation and roll on already-projected proxy images (used for cylindrical/spherical modes).
    ///
    /// Args:
    ///   fromProxy: Projected proxy of frame `i + 1`.
    ///   toProxy: Projected proxy of frame `i`.
    ///   initialOffset: Initial `(du, dv)` guess in proxy pixels.
    ///
    /// Returns:
    ///   Refined `(du, dv)` offset in proxy pixels and overlap NCC score.
    static func refineProjectedTranslation(
        fromProxy: PanoramaLinearImage,
        toProxy: PanoramaLinearImage,
        initialOffset: SIMD2<Double>
    ) -> (offset: SIMD2<Double>, ncc: Double) {
        let grayFrom = linearToLuminance(fromProxy)
        let grayTo = linearToLuminance(toProxy)
        let maskFrom = linearToValidMask(fromProxy)
        let maskTo = linearToValidMask(toProxy)

        var bestOffset = initialOffset
        var bestScore = maskedOverlapNCC(
            src: grayFrom, srcMask: maskFrom, srcW: fromProxy.width, srcH: fromProxy.height,
            dst: grayTo, dstMask: maskTo, dstW: toProxy.width, dstH: toProxy.height,
            dx: bestOffset.x, dy: bestOffset.y, stride: 2
        )

        // Coarse-to-fine coordinate refinement around initial projected guess.
        for step in [8.0, 4.0, 2.0, 1.0, 0.5] {
            var improved = true
            var iter = 0
            while improved && iter < 6 {
                improved = false
                iter += 1
                let candidates: [SIMD2<Double>] = [
                    SIMD2(step, 0), SIMD2(-step, 0),
                    SIMD2(0, step), SIMD2(0, -step),
                    SIMD2(step, step), SIMD2(-step, -step),
                    SIMD2(step, -step), SIMD2(-step, step)
                ]
                for delta in candidates {
                    let cand = bestOffset + delta
                    let score = maskedOverlapNCC(
                        src: grayFrom, srcMask: maskFrom, srcW: fromProxy.width, srcH: fromProxy.height,
                        dst: grayTo, dstMask: maskTo, dstW: toProxy.width, dstH: toProxy.height,
                        dx: cand.x, dy: cand.y, stride: step >= 4.0 ? 3 : 2
                    )
                    if score > bestScore + 1e-4 {
                        bestScore = score
                        bestOffset = cand
                        improved = true
                    }
                }
            }
        }
        return (bestOffset, bestScore)
    }

    // MARK: - Pairwise Registration (Vision + Corner/Patch RANSAC)

    private static func registerPair(
        from src: GrayscaleProxy,
        fromIndex: Int,
        to dst: GrayscaleProxy,
        toIndex: Int,
        enforceQualityGate: Bool
    ) throws -> PairwiseRegistration {
        try Task.checkCancellation()

        // Candidate list of proxy-space homographies mapping `src` -> `dst` in top-left coordinates.
        var candidates: [simd_double3x3] = []

        // 1. Vision translational registration.
        if let visTrans = runVisionTranslation(from: src, to: dst) {
            candidates.append(translationMatrix(dx: visTrans.x, dy: visTrans.y))
            // Also test negated vector in case of flipped orientation conventions; NCC picks the true one.
            candidates.append(translationMatrix(dx: -visTrans.x, dy: -visTrans.y))
        }

        // 2. Vision homographic registration.
        if let visH = runVisionHomography(from: src, to: dst) {
            candidates.append(visH)
            if let invVisH = invertHomography(visH) {
                candidates.append(invVisH)
            }
        }

        // 3. Coarse multi-scale grid NCC search (guarantees alignment even if Vision fails on synthetic patterns).
        let coarseDelta = coarseGridTranslationSearch(from: src, to: dst)
        candidates.append(translationMatrix(dx: coarseDelta.x, dy: coarseDelta.y))

        // Evaluate all initial candidates via direct overlap NCC in top-left pixel coordinates.
        var bestH = translationMatrix(dx: coarseDelta.x, dy: coarseDelta.y)
        var bestScore = -1.0
        var bestOverlap = 0.0

        for cand in candidates {
            guard isPhysicallyPlausibleHomography(cand, srcW: src.width, srcH: src.height) else { continue }
            let eval = evaluateHomographyNCC(cand, from: src, to: dst, stride: 3)
            if eval.overlap >= 0.06 && eval.ncc > bestScore {
                bestScore = eval.ncc
                bestOverlap = eval.overlap
                bestH = cand
            }
        }

        // 4. Corner detection + ZNCC patch matching + RANSAC refinement around the best initial transform.
        let ransac = refineWithCornerPatchRANSAC(
            initialH: bestH,
            from: src,
            to: dst
        )
        var acceptedInlierPairs = ransac.inlierPairs
        if isPhysicallyPlausibleHomography(ransac.homography, srcW: src.width, srcH: src.height) {
            let refinedEval = evaluateHomographyNCC(ransac.homography, from: src, to: dst, stride: 2)
            if refinedEval.overlap >= 0.06 && refinedEval.ncc >= bestScore - 0.015 {
                bestH = ransac.homography
                bestScore = refinedEval.ncc
                bestOverlap = refinedEval.overlap
            } else {
                // Keep only matches consistent with the winning `bestH`.
                let threshSq = 2.5 * 2.5
                acceptedInlierPairs = ransac.allMatches.filter { m in
                    let p = bestH * SIMD3<Double>(m.src.x, m.src.y, 1.0)
                    guard p.z > 1e-5 else { return false }
                    let dx = (p.x / p.z) - m.dst.x
                    let dy = (p.y / p.z) - m.dst.y
                    return (dx * dx + dy * dy) <= threshSq
                }
            }
        }

        // 5. Sub-pixel translation polish if best model is near-translational or low inlier count.
        if acceptedInlierPairs.count < 6 {
            let centerSrc = SIMD3<Double>(Double(src.width) * 0.5, Double(src.height) * 0.5, 1.0)
            let p = bestH * centerSrc
            if abs(p.z) > 1e-6 {
                let initDx = (p.x / p.z) - Double(src.width) * 0.5
                let initDy = (p.y / p.z) - Double(src.height) * 0.5
                let polished = polishTranslation(from: src, to: dst, initial: SIMD2(initDx, initDy))
                let polishedH = translationMatrix(dx: polished.x, dy: polished.y)
                let eval = evaluateHomographyNCC(polishedH, from: src, to: dst, stride: 2)
                if eval.overlap >= 0.06 && eval.ncc > bestScore {
                    bestH = polishedH
                    bestScore = eval.ncc
                    bestOverlap = eval.overlap
                    let threshSq = 3.0 * 3.0
                    acceptedInlierPairs = ransac.allMatches.filter { m in
                        let mp = polishedH * SIMD3<Double>(m.src.x, m.src.y, 1.0)
                        guard mp.z > 1e-5 else { return false }
                        let dx = (mp.x / mp.z) - m.dst.x
                        let dy = (mp.y / mp.z) - m.dst.y
                        return (dx * dx + dy * dy) <= threshSq
                    }
                }
            }
        }

        // 6. Registration quality gate: reject degenerate non-overlapping frame pairs instead of emitting garbage warps.
        let finalInlierCount = acceptedInlierPairs.count
        if enforceQualityGate {
            if bestOverlap < 0.06 {
                throw PanoramaError.registrationFailed(
                    "Frames \(toIndex + 1) and \(fromIndex + 1) do not overlap sufficiently (\(Int((bestOverlap * 100.0).rounded()))% overlap)."
                )
            }
            if bestScore < 0.15 && finalInlierCount < 4 {
                throw PanoramaError.registrationFailed(
                    "Frames \(toIndex + 1) and \(fromIndex + 1) could not be confidently aligned (NCC \(String(format: "%.2f", bestScore)), \(finalInlierCount) inliers)."
                )
            }
        }

        // Convert proxy-space homography to full-resolution source pixel coordinates:
        // H_full = S_dst^-1 * H_proxy * S_src
        let scaleSrc = src.scaleFromSource
        let scaleDst = dst.scaleFromSource
        let invScaleSrc = 1.0 / max(scaleSrc, 1e-9)
        let invScaleDst = 1.0 / max(scaleDst, 1e-9)
        let sSrc = simd_double3x3(
            SIMD3<Double>(scaleSrc, 0, 0),
            SIMD3<Double>(0, scaleSrc, 0),
            SIMD3<Double>(0, 0, 1)
        )
        let invSDst = simd_double3x3(
            SIMD3<Double>(invScaleDst, 0, 0),
            SIMD3<Double>(0, invScaleDst, 0),
            SIMD3<Double>(0, 0, 1)
        )
        let fullH = normalizeHomography(invSDst * bestH * sSrc)

        // Convert consensus RANSAC inlier correspondences to full-resolution source coordinates.
        let fullResMatches: [PanoramaFeatureMatch] = acceptedInlierPairs.map { pair in
            PanoramaFeatureMatch(
                fromIndex: fromIndex,
                toIndex: toIndex,
                fromPoint: pair.src * invScaleSrc,
                toPoint: pair.dst * invScaleDst,
                confidence: Float(max(0.0, min(1.0, pair.ncc)))
            )
        }

        // Extract full-res center translation, rotation, and scale.
        let srcCenter = SIMD3<Double>(Double(src.sourceWidth) * 0.5, Double(src.sourceHeight) * 0.5, 1.0)
        let dstCenter = SIMD2<Double>(Double(dst.sourceWidth) * 0.5, Double(dst.sourceHeight) * 0.5)
        let mappedCenter = fullH * srcCenter
        let mappedXY = SIMD2<Double>(
            mappedCenter.x / max(abs(mappedCenter.z), 1e-6),
            mappedCenter.y / max(abs(mappedCenter.z), 1e-6)
        )
        let translation = mappedXY - dstCenter

        // Local Jacobian at source center gives instantaneous rotation & scale.
        let eps = 10.0
        let rightP = fullH * SIMD3<Double>(srcCenter.x + eps, srcCenter.y, 1.0)
        let rightXY = SIMD2<Double>(rightP.x / rightP.z, rightP.y / rightP.z) - mappedXY
        let rotation = atan2(rightXY.y, rightXY.x)
        let scale = max(0.5, min(2.0, simd_length(rightXY) / eps))

        return PairwiseRegistration(
            fromIndex: fromIndex,
            toIndex: toIndex,
            homography: fullH,
            translation: translation,
            rotationRadians: rotation,
            scale: scale,
            nccScore: bestScore,
            overlapRatio: bestOverlap,
            inlierCount: finalInlierCount,
            inlierMatches: fullResMatches
        )
    }

    // MARK: - Apple Vision Requests

    private static func runVisionTranslation(from src: GrayscaleProxy, to dst: GrayscaleProxy) -> SIMD2<Double>? {
        let request = VNTranslationalImageRegistrationRequest(targetedCGImage: src.cgImage, options: [:])
        let handler = VNImageRequestHandler(cgImage: dst.cgImage, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return nil
        }
        guard let obs = request.results?.first as? VNImageTranslationAlignmentObservation else {
            return nil
        }
        let t = obs.alignmentTransform
        // Convert Vision bottom-left translation to top-left coordinates.
        let tx = Double(t.tx)
        let ty = Double(dst.height - src.height) - Double(t.ty)
        guard tx.isFinite, ty.isFinite else { return nil }
        return SIMD2<Double>(tx, ty)
    }

    private static func runVisionHomography(from src: GrayscaleProxy, to dst: GrayscaleProxy) -> simd_double3x3? {
        let request = VNHomographicImageRegistrationRequest(targetedCGImage: src.cgImage, options: [:])
        let handler = VNImageRequestHandler(cgImage: dst.cgImage, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return nil
        }
        guard let obs = request.results?.first as? VNImageHomographicAlignmentObservation else {
            return nil
        }
        let m = obs.warpTransform
        let visH = simd_double3x3(
            SIMD3<Double>(Double(m.columns.0.x), Double(m.columns.0.y), Double(m.columns.0.z)),
            SIMD3<Double>(Double(m.columns.1.x), Double(m.columns.1.y), Double(m.columns.1.z)),
            SIMD3<Double>(Double(m.columns.2.x), Double(m.columns.2.y), Double(m.columns.2.z))
        )
        // Flip Y from Vision bottom-left to top-left pixel coordinates: F_dst * visH * F_src.
        let fSrc = yFlipMatrix(height: Double(src.height))
        let fDst = yFlipMatrix(height: Double(dst.height))
        let tlH = normalizeHomography(fDst * visH * fSrc)
        return tlH
    }

    // MARK: - Coarse Grid Search & Translation Polish

    private static func coarseGridTranslationSearch(from src: GrayscaleProxy, to dst: GrayscaleProxy) -> SIMD2<Double> {
        let maxShiftX = Int(Double(dst.width) * 0.80)
        let maxShiftY = Int(Double(dst.height) * 0.55)
        let coarseStep = max(8, min(dst.width, dst.height) / 24)

        var best = SIMD2<Double>(0, 0)
        var bestScore = -1.0

        var dy = -maxShiftY
        while dy <= maxShiftY {
            var dx = -maxShiftX
            while dx <= maxShiftX {
                let eval = evaluateTranslationNCC(
                    dx: Double(dx), dy: Double(dy), from: src, to: dst, stride: 6
                )
                if eval.overlap >= 0.14 && eval.ncc > bestScore {
                    bestScore = eval.ncc
                    best = SIMD2<Double>(Double(dx), Double(dy))
                }
                dx += coarseStep
            }
            dy += coarseStep
        }
        return polishTranslation(from: src, to: dst, initial: best)
    }

    private static func polishTranslation(
        from src: GrayscaleProxy,
        to dst: GrayscaleProxy,
        initial: SIMD2<Double>
    ) -> SIMD2<Double> {
        var best = initial
        var bestScore = evaluateTranslationNCC(dx: best.x, dy: best.y, from: src, to: dst, stride: 3).ncc

        for step in [8.0, 4.0, 2.0, 1.0, 0.5] {
            var improved = true
            var guardCount = 0
            while improved && guardCount < 6 {
                improved = false
                guardCount += 1
                for (ox, oy) in [(step, 0.0), (-step, 0.0), (0.0, step), (0.0, -step),
                                 (step, step), (-step, -step), (step, -step), (-step, step)] {
                    let cx = best.x + ox
                    let cy = best.y + oy
                    let eval = evaluateTranslationNCC(
                        dx: cx, dy: cy, from: src, to: dst, stride: step >= 4.0 ? 4 : 2
                    )
                    if eval.overlap >= 0.10 && eval.ncc > bestScore + 1e-4 {
                        bestScore = eval.ncc
                        best = SIMD2<Double>(cx, cy)
                        improved = true
                    }
                }
            }
        }
        return best
    }

    // MARK: - Harris Corners + ZNCC Patch Matching + RANSAC

    private struct ProxyMatch {
        let src: SIMD2<Double>
        let dst: SIMD2<Double>
        let ncc: Double
    }

    private static func refineWithCornerPatchRANSAC(
        initialH: simd_double3x3,
        from src: GrayscaleProxy,
        to dst: GrayscaleProxy
    ) -> (homography: simd_double3x3, inlierPairs: [ProxyMatch], allMatches: [ProxyMatch]) {
        let corners = detectHarrisCorners(in: src, maxCorners: 220)
        guard corners.count >= 6 else {
            return (initialH, [], [])
        }

        // Guided ZNCC patch match for each corner predicted into `dst` by `initialH`.
        let patchRadius = 5
        let searchRadius = 10
        var proxyMatches: [ProxyMatch] = []
        proxyMatches.reserveCapacity(corners.count)

        for pt in corners {
            let projected = initialH * SIMD3<Double>(pt.x, pt.y, 1.0)
            guard projected.z > 1e-5 else { continue }
            let predX = projected.x / projected.z
            let predY = projected.y / projected.z

            let margin = Double(patchRadius + searchRadius + 2)
            guard predX >= margin, predY >= margin,
                  predX <= Double(dst.width) - margin,
                  predY <= Double(dst.height) - margin else {
                continue
            }

            if let matched = matchPatchZNCC(
                src: src, srcPt: pt,
                dst: dst, approxDst: SIMD2<Double>(predX, predY),
                patchRadius: patchRadius, searchRadius: searchRadius
            ), matched.ncc > 0.72 {
                proxyMatches.append(ProxyMatch(src: pt, dst: matched.point, ncc: matched.ncc))
            }
        }

        guard proxyMatches.count >= 4 else {
            return (initialH, proxyMatches, proxyMatches)
        }

        let matches: [(SIMD2<Double>, SIMD2<Double>)] = proxyMatches.map { ($0.src, $0.dst) }

        // Deterministic PRNG for reproducible RANSAC across runs.
        var rngState: UInt64 = 0x517CC1B727220A95
        @inline(__always)
        func nextRandom(_ upper: Int) -> Int {
            rngState = rngState &* 6364136223846793005 &+ 1442695040888963407
            return Int((rngState >> 33) % UInt64(upper))
        }

        let inlierThresholdSq = 2.5 * 2.5
        var bestInliers: [Int] = []
        var bestModel = initialH

        // First score initialH itself.
        bestInliers = inlierIndices(for: initialH, matches: matches, thresholdSq: inlierThresholdSq)

        // RANSAC over similarity (2-point) and projective homography (4-point) models.
        let iterations = min(240, max(60, matches.count * 2))
        for iter in 0..<iterations {
            let useHomography = (matches.count >= 8) && (iter % 2 == 1)
            let candidate: simd_double3x3?
            if useHomography {
                var idx = [Int]()
                idx.reserveCapacity(4)
                var attempts = 0
                while idx.count < 4 && attempts < 20 {
                    let r = nextRandom(matches.count)
                    if !idx.contains(r) { idx.append(r) }
                    attempts += 1
                }
                guard idx.count == 4 else { continue }
                let sample = idx.map { matches[$0] }
                candidate = estimateHomographyDLT(correspondences: sample)
            } else {
                let i0 = nextRandom(matches.count)
                var i1 = nextRandom(matches.count)
                if i1 == i0 { i1 = (i0 + 1) % matches.count }
                candidate = estimateSimilarity(correspondences: [matches[i0], matches[i1]])
            }

            guard let h = candidate, isPhysicallyPlausibleHomography(h, srcW: src.width, srcH: src.height) else {
                continue
            }
            let inliers = inlierIndices(for: h, matches: matches, thresholdSq: inlierThresholdSq)
            if inliers.count > bestInliers.count {
                bestInliers = inliers
                bestModel = h
            }
        }

        // Refit final model using all consensus inliers.
        if bestInliers.count >= 6 {
            let inlierPairs = bestInliers.map { matches[$0] }
            if let refitH = estimateHomographyDLT(correspondences: inlierPairs),
               isPhysicallyPlausibleHomography(refitH, srcW: src.width, srcH: src.height) {
                let refitIdx = inlierIndices(for: refitH, matches: matches, thresholdSq: inlierThresholdSq)
                if refitIdx.count >= bestInliers.count - 1 {
                    return (refitH, refitIdx.map { proxyMatches[$0] }, proxyMatches)
                }
            }
        }
        if bestInliers.count >= 3 {
            let inlierPairs = bestInliers.map { matches[$0] }
            if let refitSim = estimateSimilarity(correspondences: inlierPairs),
               isPhysicallyPlausibleHomography(refitSim, srcW: src.width, srcH: src.height) {
                let refitIdx = inlierIndices(for: refitSim, matches: matches, thresholdSq: inlierThresholdSq)
                if refitIdx.count >= bestInliers.count {
                    return (refitSim, refitIdx.map { proxyMatches[$0] }, proxyMatches)
                }
            }
        }

        return (bestModel, bestInliers.map { proxyMatches[$0] }, proxyMatches)
    }

    private static func detectHarrisCorners(in proxy: GrayscaleProxy, maxCorners: Int) -> [SIMD2<Double>] {
        let w = proxy.width
        let h = proxy.height
        guard w > 24, h > 24 else { return [] }

        var response = [Float](repeating: 0, count: w * h)
        var ix = [Float](repeating: 0, count: w * h)
        var iy = [Float](repeating: 0, count: w * h)

        proxy.pixels.withUnsafeBufferPointer { p in
            for y in 1..<(h - 1) {
                let row = y * w
                for x in 1..<(w - 1) {
                    let gx = (p[row + x + 1] - p[row + x - 1]) * 0.5
                    let gy = (p[row + w + x] - p[row - w + x]) * 0.5
                    ix[row + x] = gx
                    iy[row + x] = gy
                }
            }
        }

        // Compute Harris response in 3x3 local window using vDSP-friendly scalar accumulation.
        let margin = 8
        for y in margin..<(h - margin) {
            for x in margin..<(w - margin) {
                var sxx: Float = 0
                var syy: Float = 0
                var sxy: Float = 0
                for dy in -1...1 {
                    let r = (y + dy) * w
                    for dx in -1...1 {
                        let gx = ix[r + x + dx]
                        let gy = iy[r + x + dx]
                        sxx += gx * gx
                        syy += gy * gy
                        sxy += gx * gy
                    }
                }
                let det = sxx * syy - sxy * sxy
                let trace = sxx + syy
                let rVal = det - 0.04 * trace * trace
                if rVal > 1e-5 {
                    response[y * w + x] = rVal
                }
            }
        }

        // Grid-stratified non-maximum suppression so corners span the entire image evenly.
        let cellSize = max(16, min(w, h) / 14)
        var candidates: [(SIMD2<Double>, Float)] = []
        var gy = margin
        while gy < h - margin {
            var gx = margin
            while gx < w - margin {
                let yEnd = min(gy + cellSize, h - margin)
                let xEnd = min(gx + cellSize, w - margin)
                var bestR: Float = 0
                var bestX = -1
                var bestY = -1
                for y in gy..<yEnd {
                    let row = y * w
                    for x in gx..<xEnd {
                        let v = response[row + x]
                        if v > bestR {
                            bestR = v
                            bestX = x
                            bestY = y
                        }
                    }
                }
                if bestX >= 0 {
                    candidates.append((SIMD2<Double>(Double(bestX), Double(bestY)), bestR))
                }
                gx += cellSize
            }
            gy += cellSize
        }

        candidates.sort { $0.1 > $1.1 }
        return Array(candidates.prefix(maxCorners).map(\.0))
    }

    private static func matchPatchZNCC(
        src: GrayscaleProxy,
        srcPt: SIMD2<Double>,
        dst: GrayscaleProxy,
        approxDst: SIMD2<Double>,
        patchRadius: Int,
        searchRadius: Int
    ) -> (point: SIMD2<Double>, ncc: Double)? {
        let sx0 = Int(srcPt.x.rounded())
        let sy0 = Int(srcPt.y.rounded())
        guard sx0 >= patchRadius, sy0 >= patchRadius,
              sx0 < src.width - patchRadius, sy0 < src.height - patchRadius else {
            return nil
        }

        let patchSide = patchRadius * 2 + 1
        let patchLen = patchSide * patchSide
        var srcPatch = [Float](repeating: 0, count: patchLen)
        var idx = 0
        for dy in -patchRadius...patchRadius {
            let row = (sy0 + dy) * src.width
            for dx in -patchRadius...patchRadius {
                srcPatch[idx] = src.pixels[row + sx0 + dx]
                idx += 1
            }
        }

        // Normalize source patch using vDSP.
        var srcMean: Float = 0
        vDSP_meanv(srcPatch, 1, &srcMean, vDSP_Length(patchLen))
        var negMean = -srcMean
        vDSP_vsadd(srcPatch, 1, &negMean, &srcPatch, 1, vDSP_Length(patchLen))
        var srcEnergy: Float = 0
        vDSP_svesq(srcPatch, 1, &srcEnergy, vDSP_Length(patchLen))
        guard srcEnergy > 1e-4 else { return nil }
        let srcNorm = sqrt(srcEnergy)

        let dxCenter = Int(approxDst.x.rounded())
        let dyCenter = Int(approxDst.y.rounded())
        var dstPatch = [Float](repeating: 0, count: patchLen)

        var bestX = dxCenter
        var bestY = dyCenter
        var bestNCC: Float = -2.0

        // Coarse step 2 then refine +/- 1 around best integer match.
        func evalAt(_ cx: Int, _ cy: Int) -> Float {
            guard cx >= patchRadius, cy >= patchRadius,
                  cx < dst.width - patchRadius, cy < dst.height - patchRadius else {
                return -2.0
            }
            var k = 0
            for py in -patchRadius...patchRadius {
                let row = (cy + py) * dst.width
                for px in -patchRadius...patchRadius {
                    dstPatch[k] = dst.pixels[row + cx + px]
                    k += 1
                }
            }
            var mean: Float = 0
            vDSP_meanv(dstPatch, 1, &mean, vDSP_Length(patchLen))
            var nMean = -mean
            vDSP_vsadd(dstPatch, 1, &nMean, &dstPatch, 1, vDSP_Length(patchLen))
            var energy: Float = 0
            vDSP_svesq(dstPatch, 1, &energy, vDSP_Length(patchLen))
            guard energy > 1e-4 else { return -2.0 }
            var dot: Float = 0
            vDSP_dotpr(srcPatch, 1, dstPatch, 1, &dot, vDSP_Length(patchLen))
            return dot / (srcNorm * sqrt(energy))
        }

        for oy in stride(from: -searchRadius, through: searchRadius, by: 2) {
            for ox in stride(from: -searchRadius, through: searchRadius, by: 2) {
                let score = evalAt(dxCenter + ox, dyCenter + oy)
                if score > bestNCC {
                    bestNCC = score
                    bestX = dxCenter + ox
                    bestY = dyCenter + oy
                }
            }
        }

        let refineX = bestX
        let refineY = bestY
        for oy in -1...1 {
            for ox in -1...1 {
                let score = evalAt(refineX + ox, refineY + oy)
                if score > bestNCC {
                    bestNCC = score
                    bestX = refineX + ox
                    bestY = refineY + oy
                }
            }
        }

        // Parabolic subpixel peak refinement.
        let sLeft = evalAt(bestX - 1, bestY)
        let sRight = evalAt(bestX + 1, bestY)
        let sUp = evalAt(bestX, bestY - 1)
        let sDown = evalAt(bestX, bestY + 1)

        var subX = Double(bestX)
        var subY = Double(bestY)
        let denomX = Double(sLeft - 2 * bestNCC + sRight)
        if abs(denomX) > 1e-5 {
            subX += max(-0.5, min(0.5, 0.5 * Double(sLeft - sRight) / denomX))
        }
        let denomY = Double(sUp - 2 * bestNCC + sDown)
        if abs(denomY) > 1e-5 {
            subY += max(-0.5, min(0.5, 0.5 * Double(sUp - sDown) / denomY))
        }

        return (SIMD2<Double>(subX, subY), Double(bestNCC))
    }

    // MARK: - Geometric Estimators (Similarity & Normalized DLT Homography)

    private static func estimateSimilarity(correspondences: [(SIMD2<Double>, SIMD2<Double>)]) -> simd_double3x3? {
        let n = correspondences.count
        guard n >= 2 else { return nil }

        // Solve linear least squares for [a, b, tx, ty] where:
        // x' = a*x - b*y + tx,  y' = b*x + a*y + ty
        var ata = [Double](repeating: 0, count: 16)
        var atb = [Double](repeating: 0, count: 4)

        for (src, dst) in correspondences {
            let r1: [Double] = [src.x, -src.y, 1.0, 0.0]
            let r2: [Double] = [src.y, src.x, 0.0, 1.0]
            for i in 0..<4 {
                atb[i] += r1[i] * dst.x + r2[i] * dst.y
                for j in 0..<4 {
                    ata[i * 4 + j] += r1[i] * r1[j] + r2[i] * r2[j]
                }
            }
        }
        for i in 0..<4 { ata[i * 4 + i] += 1e-8 }

        guard let sol = solveLinearSystem(matrix: ata, rhs: atb, dimension: 4) else {
            return nil
        }
        let a = sol[0]
        let b = sol[1]
        let tx = sol[2]
        let ty = sol[3]
        return simd_double3x3(
            SIMD3<Double>(a, b, 0),
            SIMD3<Double>(-b, a, 0),
            SIMD3<Double>(tx, ty, 1)
        )
    }

    private static func estimateHomographyDLT(correspondences: [(SIMD2<Double>, SIMD2<Double>)]) -> simd_double3x3? {
        let n = correspondences.count
        guard n >= 4 else { return nil }

        // Hartley isotropic normalization for numerical stability.
        guard let (normSrc, tSrc) = hartleyNormalize(correspondences.map(\.0)),
              let (normDst, tDst) = hartleyNormalize(correspondences.map(\.1)),
              let invTDst = invertHomography(tDst) else {
            return nil
        }

        // Fix h_33 = 1 and solve 8x8 normal equations (A^T A) h = A^T b.
        var ata = [Double](repeating: 0, count: 64)
        var atb = [Double](repeating: 0, count: 8)

        for k in 0..<n {
            let x = normSrc[k].x
            let y = normSrc[k].y
            let u = normDst[k].x
            let v = normDst[k].y

            let row1: [Double] = [x, y, 1, 0, 0, 0, -u * x, -u * y]
            let row2: [Double] = [0, 0, 0, x, y, 1, -v * x, -v * y]

            for i in 0..<8 {
                atb[i] += row1[i] * u + row2[i] * v
                for j in 0..<8 {
                    ata[i * 8 + j] += row1[i] * row1[j] + row2[i] * row2[j]
                }
            }
        }
        // Mild Tikhonov regularization keeps perspective terms well-behaved on near-planar overlaps.
        ata[6 * 8 + 6] += 1e-4
        ata[7 * 8 + 7] += 1e-4
        for i in 0..<6 { ata[i * 8 + i] += 1e-7 }

        guard let h = solveLinearSystem(matrix: ata, rhs: atb, dimension: 8) else {
            return nil
        }

        // Column-major simd_double3x3 from row-major homography entries.
        let hNorm = simd_double3x3(
            SIMD3<Double>(h[0], h[3], h[6]),
            SIMD3<Double>(h[1], h[4], h[7]),
            SIMD3<Double>(h[2], h[5], 1.0)
        )
        return normalizeHomography(invTDst * hNorm * tSrc)
    }

    private static func hartleyNormalize(_ pts: [SIMD2<Double>]) -> ([SIMD2<Double>], simd_double3x3)? {
        guard !pts.isEmpty else { return nil }
        var mean = SIMD2<Double>.zero
        for p in pts { mean += p }
        mean /= Double(pts.count)

        var meanDist = 0.0
        for p in pts { meanDist += simd_length(p - mean) }
        meanDist /= Double(pts.count)
        guard meanDist > 1e-6 else { return nil }

        let scale = sqrt(2.0) / meanDist
        let normalized = pts.map { ($0 - mean) * scale }
        let t = simd_double3x3(
            SIMD3<Double>(scale, 0, 0),
            SIMD3<Double>(0, scale, 0),
            SIMD3<Double>(-mean.x * scale, -mean.y * scale, 1.0)
        )
        return (normalized, t)
    }

    // MARK: - Global Bundle Leveling & Drift Estimation

    /// Builds anchor-referenced planar homographies by traversing a Maximum Spanning Tree (Prim)
    /// weighted by edge confidence (`inlierCount` + photometric overlap quality) so multi-row sweeps
    /// propagate through the strongest overlap paths instead of fragile row-turn transitions.
    private static func buildSpanningTreeHomographies(
        frameCount: Int,
        anchorIndex: Int,
        edges: [PairwiseRegistration]
    ) -> [simd_double3x3] {
        var homographies = [simd_double3x3](repeating: matrix_identity_double3x3, count: frameCount)
        var visited = [Bool](repeating: false, count: frameCount)
        visited[anchorIndex] = true

        // Precompute undirected adjacency with directed step homography `H_neighbor_to_current`.
        var adj: [[(neighbor: Int, stepToCurrent: simd_double3x3, weight: Double)]] = Array(
            repeating: [],
            count: frameCount
        )
        for edge in edges {
            let w = Double(edge.inlierCount) * 0.5 + max(0.05, edge.nccScore) * max(0.05, edge.overlapRatio) * 20.0
            // edge.homography maps fromIndex -> toIndex.
            adj[edge.toIndex].append((neighbor: edge.fromIndex, stepToCurrent: edge.homography, weight: w))
            if let invH = invertHomography(edge.homography) {
                adj[edge.fromIndex].append((neighbor: edge.toIndex, stepToCurrent: invH, weight: w))
            }
        }

        for _ in 1..<frameCount {
            var bestParent = -1
            var bestChild = -1
            var bestStep = matrix_identity_double3x3
            var bestWeight = -Double.greatestFiniteMagnitude

            for u in 0..<frameCount where visited[u] {
                for item in adj[u] where !visited[item.neighbor] {
                    if item.weight > bestWeight {
                        bestWeight = item.weight
                        bestParent = u
                        bestChild = item.neighbor
                        bestStep = item.stepToCurrent
                    }
                }
            }
            guard bestParent >= 0, bestChild >= 0 else { break }
            visited[bestChild] = true
            homographies[bestChild] = normalizeHomography(homographies[bestParent] * bestStep)
        }
        return homographies
    }

    private static func solveGlobalOffsets(
        frameCount: Int,
        anchorIndex: Int,
        edges: [PairwiseRegistration]
    ) -> (centers: [SIMD2<Double>], rolls: [Double]) {
        // Solve weighted normal equations: min sum w_e || (p_from - p_to) - delta_e ||^2 with p_anchor = 0.
        var ata = [Double](repeating: 0, count: frameCount * frameCount)
        var bx = [Double](repeating: 0, count: frameCount)
        var by = [Double](repeating: 0, count: frameCount)
        var br = [Double](repeating: 0, count: frameCount)

        for edge in edges {
            let i = edge.fromIndex
            let j = edge.toIndex
            let w = max(0.25, max(0.0, edge.nccScore) * max(0.1, edge.overlapRatio) * 4.0)
            ata[i * frameCount + i] += w
            ata[j * frameCount + j] += w
            ata[i * frameCount + j] -= w
            ata[j * frameCount + i] -= w

            bx[i] += w * edge.translation.x
            bx[j] -= w * edge.translation.x
            by[i] += w * edge.translation.y
            by[j] -= w * edge.translation.y
            br[i] += w * edge.rotationRadians
            br[j] -= w * edge.rotationRadians
        }

        // Pin anchor frame strongly to zero.
        let pinWeight = 1e6
        ata[anchorIndex * frameCount + anchorIndex] += pinWeight

        let solvedX = solveLinearSystem(matrix: ata, rhs: bx, dimension: frameCount) ?? [Double](repeating: 0, count: frameCount)
        let solvedY = solveLinearSystem(matrix: ata, rhs: by, dimension: frameCount) ?? [Double](repeating: 0, count: frameCount)
        let solvedR = solveLinearSystem(matrix: ata, rhs: br, dimension: frameCount) ?? [Double](repeating: 0, count: frameCount)

        var centers = [SIMD2<Double>](repeating: .zero, count: frameCount)
        var rolls = [Double](repeating: 0, count: frameCount)
        for i in 0..<frameCount {
            centers[i] = SIMD2<Double>(solvedX[i] - solvedX[anchorIndex], solvedY[i] - solvedY[anchorIndex])
            rolls[i] = max(-0.20, min(0.20, solvedR[i] - solvedR[anchorIndex]))
        }
        return (centers, rolls)
    }

    private static func computeHorizontalDriftAngle(centers: [SIMD2<Double>]) -> Double {
        let n = centers.count
        guard n >= 2 else { return 0.0 }
        let xs = centers.map(\.x)
        let ys = centers.map(\.y)

        var meanX = 0.0
        var meanY = 0.0
        vDSP_meanvD(xs, 1, &meanX, vDSP_Length(n))
        vDSP_meanvD(ys, 1, &meanY, vDSP_Length(n))

        var dx = [Double](repeating: 0, count: n)
        var dy = [Double](repeating: 0, count: n)
        var negMX = -meanX
        var negMY = -meanY
        vDSP_vsaddD(xs, 1, &negMX, &dx, 1, vDSP_Length(n))
        vDSP_vsaddD(ys, 1, &negMY, &dy, 1, vDSP_Length(n))

        var sxx = 0.0
        var sxy = 0.0
        vDSP_dotprD(dx, 1, dx, 1, &sxx, vDSP_Length(n))
        vDSP_dotprD(dx, 1, dy, 1, &sxy, vDSP_Length(n))
        guard sxx > 1.0 else { return 0.0 }

        let slope = sxy / sxx
        // Leveling rotates opposite the sweep slope; clamp conservatively to +/- 8 degrees.
        let angle = -atan(slope)
        let maxAutoRadians = 8.0 * .pi / 180.0
        return max(-maxAutoRadians, min(maxAutoRadians, angle))
    }

    // MARK: - Photometric Overlap Verification & Math Helpers

    private static func evaluateTranslationNCC(
        dx: Double,
        dy: Double,
        from src: GrayscaleProxy,
        to dst: GrayscaleProxy,
        stride: Int
    ) -> (ncc: Double, overlap: Double) {
        let idx = Int(dx.rounded())
        let idy = Int(dy.rounded())
        let xStart = max(0, -idx)
        let yStart = max(0, -idy)
        let xEnd = min(src.width, dst.width - idx)
        let yEnd = min(src.height, dst.height - idy)
        guard xEnd > xStart + 8, yEnd > yStart + 8 else {
            return (-1.0, 0.0)
        }

        var sumA = 0.0
        var sumB = 0.0
        var sumAA = 0.0
        var sumBB = 0.0
        var sumAB = 0.0
        var count = 0

        let step = max(1, stride)
        var y = yStart
        while y < yEnd {
            let srcRow = y * src.width
            let dstRow = (y + idy) * dst.width
            var x = xStart
            while x < xEnd {
                let a = Double(src.pixels[srcRow + x])
                let b = Double(dst.pixels[dstRow + x + idx])
                sumA += a
                sumB += b
                sumAA += a * a
                sumBB += b * b
                sumAB += a * b
                count += 1
                x += step
            }
            y += step
        }

        guard count >= 24 else { return (-1.0, 0.0) }
        let invN = 1.0 / Double(count)
        let meanA = sumA * invN
        let meanB = sumB * invN
        let varA = max(0.0, sumAA * invN - meanA * meanA)
        let varB = max(0.0, sumBB * invN - meanB * meanB)
        let denom = sqrt(varA * varB)
        let overlap = Double((xEnd - xStart) * (yEnd - yStart)) / Double(src.width * src.height)
        if denom < 1e-6 {
            // Flat regions: score via similarity of mean intensity.
            let diff = abs(meanA - meanB)
            return (max(-1.0, 1.0 - diff * 4.0), overlap)
        }
        let cov = sumAB * invN - meanA * meanB
        return (cov / denom, overlap)
    }

    private static func evaluateHomographyNCC(
        _ h: simd_double3x3,
        from src: GrayscaleProxy,
        to dst: GrayscaleProxy,
        stride: Int
    ) -> (ncc: Double, overlap: Double) {
        var sumA = 0.0
        var sumB = 0.0
        var sumAA = 0.0
        var sumBB = 0.0
        var sumAB = 0.0
        var count = 0
        var totalSampled = 0

        let step = max(1, stride)
        var y = 0
        while y < src.height {
            let srcRow = y * src.width
            var x = 0
            while x < src.width {
                totalSampled += 1
                let p = h * SIMD3<Double>(Double(x), Double(y), 1.0)
                if p.z > 1e-5 {
                    let dx = p.x / p.z
                    let dy = p.y / p.z
                    if dx >= 0, dy >= 0, dx < Double(dst.width - 1), dy < Double(dst.height - 1) {
                        let a = Double(src.pixels[srcRow + x])
                        let b = sampleGrayBilinear(dst, x: dx, y: dy)
                        sumA += a
                        sumB += b
                        sumAA += a * a
                        sumBB += b * b
                        sumAB += a * b
                        count += 1
                    }
                }
                x += step
            }
            y += step
        }

        let overlap = totalSampled > 0 ? Double(count) / Double(totalSampled) : 0.0
        guard count >= 24 else { return (-1.0, overlap) }
        let invN = 1.0 / Double(count)
        let meanA = sumA * invN
        let meanB = sumB * invN
        let varA = max(0.0, sumAA * invN - meanA * meanA)
        let varB = max(0.0, sumBB * invN - meanB * meanB)
        let denom = sqrt(varA * varB)
        if denom < 1e-6 {
            return (max(-1.0, 1.0 - abs(meanA - meanB) * 4.0), overlap)
        }
        let cov = sumAB * invN - meanA * meanB
        return (cov / denom, overlap)
    }

    private static func maskedOverlapNCC(
        src: [Float], srcMask: [UInt8], srcW: Int, srcH: Int,
        dst: [Float], dstMask: [UInt8], dstW: Int, dstH: Int,
        dx: Double, dy: Double, stride: Int
    ) -> Double {
        let idx = Int(dx.rounded())
        let idy = Int(dy.rounded())
        let xStart = max(0, -idx)
        let yStart = max(0, -idy)
        let xEnd = min(srcW, dstW - idx)
        let yEnd = min(srcH, dstH - idy)
        guard xEnd > xStart + 6, yEnd > yStart + 6 else { return -1.0 }

        var sumA = 0.0
        var sumB = 0.0
        var sumAA = 0.0
        var sumBB = 0.0
        var sumAB = 0.0
        var count = 0

        let step = max(1, stride)
        var y = yStart
        while y < yEnd {
            let sRow = y * srcW
            let dRow = (y + idy) * dstW
            var x = xStart
            while x < xEnd {
                if srcMask[sRow + x] != 0 && dstMask[dRow + x + idx] != 0 {
                    let a = Double(src[sRow + x])
                    let b = Double(dst[dRow + x + idx])
                    sumA += a
                    sumB += b
                    sumAA += a * a
                    sumBB += b * b
                    sumAB += a * b
                    count += 1
                }
                x += step
            }
            y += step
        }

        guard count >= 24 else { return -1.0 }
        let invN = 1.0 / Double(count)
        let mA = sumA * invN
        let mB = sumB * invN
        let vA = max(0.0, sumAA * invN - mA * mA)
        let vB = max(0.0, sumBB * invN - mB * mB)
        let denom = sqrt(vA * vB)
        if denom < 1e-6 { return max(-1.0, 1.0 - abs(mA - mB) * 4.0) }
        return (sumAB * invN - mA * mB) / denom
    }

    private static func inlierIndices(
        for h: simd_double3x3,
        matches: [(SIMD2<Double>, SIMD2<Double>)],
        thresholdSq: Double
    ) -> [Int] {
        var result: [Int] = []
        result.reserveCapacity(matches.count)
        for (idx, pair) in matches.enumerated() {
            let p = h * SIMD3<Double>(pair.0.x, pair.0.y, 1.0)
            guard p.z > 1e-5 else { continue }
            let dx = (p.x / p.z) - pair.1.x
            let dy = (p.y / p.z) - pair.1.y
            if dx * dx + dy * dy <= thresholdSq {
                result.append(idx)
            }
        }
        return result
    }

    private static func isPhysicallyPlausibleHomography(_ h: simd_double3x3, srcW: Int, srcH: Int) -> Bool {
        // Verify all 4 corners project with positive depth and preserve non-degenerate orientation/area.
        let corners = [
            SIMD3<Double>(0, 0, 1),
            SIMD3<Double>(Double(srcW), 0, 1),
            SIMD3<Double>(Double(srcW), Double(srcH), 1),
            SIMD3<Double>(0, Double(srcH), 1)
        ]
        var pts: [SIMD2<Double>] = []
        pts.reserveCapacity(4)
        for c in corners {
            let p = h * c
            guard p.z.isFinite, p.x.isFinite, p.y.isFinite, p.z > 0.2, p.z < 5.0 else {
                return false
            }
            pts.append(SIMD2<Double>(p.x / p.z, p.y / p.z))
        }

        // Check signed polygon area (top-left coordinates: clockwise quad has positive area).
        var twiceArea = 0.0
        for i in 0..<4 {
            let a = pts[i]
            let b = pts[(i + 1) % 4]
            twiceArea += (a.x * b.y - b.x * a.y)
        }
        let area = twiceArea * 0.5
        let origArea = Double(srcW * srcH)
        guard area > origArea * 0.35 && area < origArea * 2.8 else {
            return false
        }

        // Check no massive displacement exceeding 1.25 image dimensions.
        let maxShift = Double(max(srcW, srcH)) * 1.25
        let centerSrc = SIMD3<Double>(Double(srcW) * 0.5, Double(srcH) * 0.5, 1.0)
        let cp = h * centerSrc
        let shift = simd_length(SIMD2<Double>(cp.x / cp.z - Double(srcW) * 0.5, cp.y / cp.z - Double(srcH) * 0.5))
        return shift <= maxShift
    }

    @inline(__always)
    private static func sampleGrayBilinear(_ proxy: GrayscaleProxy, x: Double, y: Double) -> Double {
        let x0 = Int(floor(x))
        let y0 = Int(floor(y))
        let x1 = min(x0 + 1, proxy.width - 1)
        let y1 = min(y0 + 1, proxy.height - 1)
        let fx = x - Double(x0)
        let fy = y - Double(y0)
        let r0 = y0 * proxy.width
        let r1 = y1 * proxy.width
        let v00 = Double(proxy.pixels[r0 + x0])
        let v10 = Double(proxy.pixels[r0 + x1])
        let v01 = Double(proxy.pixels[r1 + x0])
        let v11 = Double(proxy.pixels[r1 + x1])
        return (v00 * (1 - fx) + v10 * fx) * (1 - fy) + (v01 * (1 - fx) + v11 * fx) * fy
    }

    private static func makeGrayscaleProxy(from cgImage: CGImage, maxDimension: Int) -> GrayscaleProxy? {
        autoreleasepool {
            let srcW = cgImage.width
            let srcH = cgImage.height
            guard srcW > 0, srcH > 0 else { return nil }
            let longest = max(srcW, srcH)
            let scale = longest > maxDimension ? Double(maxDimension) / Double(longest) : 1.0
            let dstW = max(16, Int((Double(srcW) * scale).rounded()))
            let dstH = max(16, Int((Double(srcH) * scale).rounded()))

            let graySpace = CGColorSpaceCreateDeviceGray()
            var gray8 = [UInt8](repeating: 0, count: dstW * dstH)
            let proxyCG: CGImage? = gray8.withUnsafeMutableBytes { buf in
                guard let base = buf.baseAddress,
                      let ctx = CGContext(
                          data: base,
                          width: dstW,
                          height: dstH,
                          bitsPerComponent: 8,
                          bytesPerRow: dstW,
                          space: graySpace,
                          bitmapInfo: CGImageAlphaInfo.none.rawValue
                      ) else {
                    return nil
                }
                ctx.interpolationQuality = .high
                ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: dstW, height: dstH))
                return ctx.makeImage()
            }
            guard let cg = proxyCG else { return nil }

            var floats = [Float](repeating: 0, count: dstW * dstH)
            vDSP.convertElements(of: gray8, to: &floats)
            var inv255: Float = 1.0 / 255.0
            vDSP_vsmul(floats, 1, &inv255, &floats, 1, vDSP_Length(floats.count))

            return GrayscaleProxy(
                width: dstW,
                height: dstH,
                scaleFromSource: Double(dstW) / Double(srcW),
                sourceWidth: srcW,
                sourceHeight: srcH,
                pixels: floats,
                cgImage: cg
            )
        }
    }

    private static func linearToLuminance(_ img: PanoramaLinearImage) -> [Float] {
        let count = img.width * img.height
        var out = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let b = i * 4
            out[i] = 0.2126 * img.pixels[b] + 0.7152 * img.pixels[b + 1] + 0.0722 * img.pixels[b + 2]
        }
        return out
    }

    private static func linearToValidMask(_ img: PanoramaLinearImage) -> [UInt8] {
        let count = img.width * img.height
        var out = [UInt8](repeating: 0, count: count)
        for i in 0..<count {
            out[i] = img.pixels[i * 4 + 3] > 0.5 ? 1 : 0
        }
        return out
    }

    /// Solves a small dense linear system `A x = b` via partial-pivoting Gaussian elimination.
    ///
    /// Args:
    ///   matrix: Row-major `dimension × dimension` matrix `A`.
    ///   rhs: Right-hand side vector `b` of length `dimension`.
    ///   dimension: System size `N`.
    ///
    /// Returns:
    ///   Solution vector `x`, or `nil` if the matrix is singular.
    internal static func solveLinearSystem(matrix: [Double], rhs: [Double], dimension n: Int) -> [Double]? {
        guard n > 0, matrix.count == n * n, rhs.count == n else { return nil }
        var a = matrix
        var b = rhs

        for col in 0..<n {
            var pivotRow = col
            var maxVal = abs(a[col * n + col])
            for row in (col + 1)..<n {
                let v = abs(a[row * n + col])
                if v > maxVal {
                    maxVal = v
                    pivotRow = row
                }
            }
            guard maxVal > 1e-12 else { return nil }

            if pivotRow != col {
                for j in col..<n {
                    a.swapAt(col * n + j, pivotRow * n + j)
                }
                b.swapAt(col, pivotRow)
            }

            let pivot = a[col * n + col]
            for row in (col + 1)..<n {
                let factor = a[row * n + col] / pivot
                guard abs(factor) > 0 else { continue }
                a[row * n + col] = 0
                for j in (col + 1)..<n {
                    a[row * n + j] -= factor * a[col * n + j]
                }
                b[row] -= factor * b[col]
            }
        }

        var x = [Double](repeating: 0, count: n)
        for row in stride(from: n - 1, through: 0, by: -1) {
            var sum = b[row]
            for j in (row + 1)..<n {
                sum -= a[row * n + j] * x[j]
            }
            x[row] = sum / a[row * n + row]
            guard x[row].isFinite else { return nil }
        }
        return x
    }

    internal static func translationMatrix(dx: Double, dy: Double) -> simd_double3x3 {
        simd_double3x3(
            SIMD3<Double>(1, 0, 0),
            SIMD3<Double>(0, 1, 0),
            SIMD3<Double>(dx, dy, 1)
        )
    }

    internal static func yFlipMatrix(height: Double) -> simd_double3x3 {
        simd_double3x3(
            SIMD3<Double>(1, 0, 0),
            SIMD3<Double>(0, -1, 0),
            SIMD3<Double>(0, height, 1)
        )
    }

    internal static func normalizeHomography(_ h: simd_double3x3) -> simd_double3x3 {
        let s = h.columns.2.z
        guard abs(s) > 1e-12 else { return h }
        return simd_double3x3(h.columns.0 / s, h.columns.1 / s, h.columns.2 / s)
    }

    internal static func invertHomography(_ h: simd_double3x3) -> simd_double3x3? {
        let det = h.determinant
        guard det.isFinite, abs(det) > 1e-12 else { return nil }
        return normalizeHomography(h.inverse)
    }
}
