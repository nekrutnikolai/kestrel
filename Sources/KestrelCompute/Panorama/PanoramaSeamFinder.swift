import CoreGraphics
import Foundation
import simd

/// Global seam ownership map computed across the projected panorama canvas.
///
/// Storing the seam assignment globally before tiled rendering ensures identical, artifact-free
/// seam transitions across adjacent GPU/CPU tile borders.
internal struct PanoramaSeamMap: Sendable {
    /// Seam grid width in pixels.
    let width: Int
    /// Seam grid height in pixels.
    let height: Int
    /// Scale factor from full output canvas coordinates into seam grid coordinates.
    let canvasToSeamScaleX: Float
    let canvasToSeamScaleY: Float
    /// Row-major frame ownership index (`-1` for uncovered border pixels, `0..<N` for owning frame).
    let owners: [Int32]

    /// Queries the owning frame index at continuous full-canvas coordinates `(canvasX, canvasY)`.
    ///
    /// Args:
    ///   canvasX: Full-resolution canvas X coordinate.
    ///   canvasY: Full-resolution canvas Y coordinate.
    ///
    /// Returns:
    ///   Owning frame index (`0..<N`), or `-1` if uncovered.
    @inline(__always)
    func ownerAt(canvasX: Double, canvasY: Double) -> Int32 {
        let sx = max(0, min(width - 1, Int(floor(canvasX * Double(canvasToSeamScaleX)))))
        let sy = max(0, min(height - 1, Int(floor(canvasY * Double(canvasToSeamScaleY)))))
        return owners[sy * width + sx]
    }
}

/// Optimal non-monotonic Graph-Cut seam finder across panorama overlap regions using fast
/// iterative Dinic min-cut / max-flow on a compact 4-connected overlap grid (with DP fallback).
///
/// Evaluates vignette- and gain-compensated photometric color + spatial gradient mismatch energy
/// so seams curve freely around moving wildlife, tree branches, and L-shaped multi-row overlaps.
internal enum PanoramaSeamFinder {
    /// Maximum node count for direct Graph-Cut solving on an overlap strip (`~160×180` or `<= 28,000` nodes
    /// solves in `< 15 ms` on Apple Silicon with flat cache-resident arrays).
    private static let maxGraphCutNodes: Int = 28_000

    /// Computes the global optimal seam ownership map for all frames in `layout`.
    ///
    /// Args:
    ///   proxies: Downscaled linear RGBA source frames matching `layout.frames`.
    ///   layout: Resolved panorama canvas geometry (with gain and vignette parameters populated).
    ///   maxSeamDimension: Maximum width/height of the global seam optimization grid (default `960`).
    ///
    /// Returns:
    ///   A `PanoramaSeamMap` covering the entire output canvas.
    ///
    /// Throws:
    ///   `CancellationError` if the active task is cancelled.
    static func computeSeamMap(
        proxies: [PanoramaLinearImage],
        layout: PanoramaCanvasLayout,
        maxSeamDimension: Int = 960
    ) throws -> PanoramaSeamMap {
        try Task.checkCancellation()
        let longest = max(layout.canvasWidth, layout.canvasHeight)
        let scale = longest > maxSeamDimension ? Double(maxSeamDimension) / Double(longest) : 1.0
        let seamW = max(16, Int((Double(layout.canvasWidth) * scale).rounded()))
        let seamH = max(16, Int((Double(layout.canvasHeight) * scale).rounded()))
        let scaleX = Double(seamW) / Double(max(layout.canvasWidth, 1))
        let scaleY = Double(seamH) / Double(max(layout.canvasHeight, 1))
        let invScaleX = 1.0 / scaleX
        let invScaleY = 1.0 / scaleY

        let pixelCount = seamW * seamH
        var owners = [Int32](repeating: -1, count: pixelCount)
        var compositeRGB = [Float](repeating: 0, count: pixelCount * 3)

        let count = layout.frames.count
        let orderedIndices = Array(0..<count)
        let vignette = layout.vignette

        var currentFrameRGB = [Float](repeating: 0, count: pixelCount * 3)
        var currentFrameValid = [UInt8](repeating: 0, count: pixelCount)

        for frameIdx in orderedIndices {
            try Task.checkCancellation()
            // Zero per-frame validity mask before evaluating this frame so stale pixels from prior
            // frames never corrupt Graph-Cut source terminals, cut direction, or border gradients.
            currentFrameValid.withUnsafeMutableBytes { buf in
                if let base = buf.baseAddress, buf.count > 0 {
                    memset(base, 0, buf.count)
                }
            }

            let frame = layout.frames[frameIdx]
            let proxy = proxies[frameIdx]
            let gain = frame.linearGain
            let halfW = Double(frame.sourceWidth) * 0.5
            let halfH = Double(frame.sourceHeight) * 0.5
            let invHalfDiagSq = 1.0 / max(1.0, halfW * halfW + halfH * halfH)

            let rawMinX = frame.canvasBounds.minX * scaleX
            let rawMinY = frame.canvasBounds.minY * scaleY
            let rawMaxX = frame.canvasBounds.maxX * scaleX
            let rawMaxY = frame.canvasBounds.maxY * scaleY
            guard rawMinX.isFinite, rawMinY.isFinite, rawMaxX.isFinite, rawMaxY.isFinite else {
                continue
            }
            let bx0 = max(0, min(seamW, Int(floor(rawMinX)) - 1))
            let by0 = max(0, min(seamH, Int(floor(rawMinY)) - 1))
            let bx1 = max(0, min(seamW, Int(ceil(rawMaxX)) + 1))
            let by1 = max(0, min(seamH, Int(ceil(rawMaxY)) + 1))
            guard bx1 > bx0, by1 > by0 else { continue }

            var overlapMinX = seamW
            var overlapMinY = seamH
            var overlapMaxX = -1
            var overlapMaxY = -1
            var overlapCount = 0

            var existingCenterX = 0.0
            var existingCenterY = 0.0
            var existingNearCount = 0
            var newOnlyCenterX = 0.0
            var newOnlyCenterY = 0.0
            var newOnlyCount = 0

            let srcToProxyX = Double(proxy.width) / Double(max(frame.sourceWidth, 1))
            let srcToProxyY = Double(proxy.height) / Double(max(frame.sourceHeight, 1))

            for y in by0..<by1 {
                let canvasY = (Double(y) + 0.5) * invScaleY
                let rowOffset = y * seamW
                for x in bx0..<bx1 {
                    let idx = rowOffset + x
                    let canvasX = (Double(x) + 0.5) * invScaleX

                    guard let srcPt = PanoramaProjectionSolver.inverseProjectToSource(
                        canvasX: canvasX, canvasY: canvasY, frame: frame, layout: layout
                    ) else {
                        currentFrameValid[idx] = 0
                        continue
                    }
                    let sample = proxy.sampleBilinear(x: srcPt.x * srcToProxyX, y: srcPt.y * srcToProxyY)
                    guard sample.w > 0.5 else {
                        currentFrameValid[idx] = 0
                        continue
                    }

                    let rdx = srcPt.x - halfW
                    let rdy = srcPt.y - halfH
                    let r2 = Float(min(1.0, max(0.0, (rdx * rdx + rdy * rdy) * invHalfDiagSq)))
                    let invV = vignette.inverseGain(rSquared: r2)

                    currentFrameValid[idx] = 1
                    let cBase = idx * 3
                    currentFrameRGB[cBase + 0] = max(0, sample.x * gain.x * invV)
                    currentFrameRGB[cBase + 1] = max(0, sample.y * gain.y * invV)
                    currentFrameRGB[cBase + 2] = max(0, sample.z * gain.z * invV)

                    if owners[idx] >= 0 {
                        overlapCount += 1
                        if x < overlapMinX { overlapMinX = x }
                        if y < overlapMinY { overlapMinY = y }
                        if x > overlapMaxX { overlapMaxX = x }
                        if y > overlapMaxY { overlapMaxY = y }
                    } else {
                        newOnlyCenterX += Double(x)
                        newOnlyCenterY += Double(y)
                        newOnlyCount += 1
                    }
                }
            }

            // If no overlap with prior frames yet, claim all valid pixels immediately.
            if overlapCount < 16 || overlapMaxX <= overlapMinX || overlapMaxY <= overlapMinY {
                for y in by0..<by1 {
                    let rowOffset = y * seamW
                    for x in bx0..<bx1 {
                        let idx = rowOffset + x
                        if currentFrameValid[idx] != 0 {
                            owners[idx] = Int32(frameIdx)
                            let cBase = idx * 3
                            compositeRGB[cBase + 0] = currentFrameRGB[cBase + 0]
                            compositeRGB[cBase + 1] = currentFrameRGB[cBase + 1]
                            compositeRGB[cBase + 2] = currentFrameRGB[cBase + 2]
                        }
                    }
                }
                continue
            }

            // Estimate which side of the overlap belongs to the existing composite vs. the new frame.
            let pad = 24
            let sx0 = max(0, overlapMinX - pad)
            let sy0 = max(0, overlapMinY - pad)
            let sx1 = min(seamW, overlapMaxX + pad + 1)
            let sy1 = min(seamH, overlapMaxY + pad + 1)
            for y in sy0..<sy1 {
                let rowOffset = y * seamW
                for x in sx0..<sx1 {
                    let idx = rowOffset + x
                    if owners[idx] >= 0 && currentFrameValid[idx] == 0 {
                        existingCenterX += Double(x)
                        existingCenterY += Double(y)
                        existingNearCount += 1
                    }
                }
            }

            let overlapW = overlapMaxX - overlapMinX + 1
            let overlapH = overlapMaxY - overlapMinY + 1

            let avgOldX = existingNearCount > 0 ? (existingCenterX / Double(existingNearCount)) : Double(overlapMinX)
            let avgOldY = existingNearCount > 0 ? (existingCenterY / Double(existingNearCount)) : Double(overlapMinY)
            let avgNewX = newOnlyCount > 0 ? (newOnlyCenterX / Double(newOnlyCount)) : Double(overlapMaxX)
            let avgNewY = newOnlyCount > 0 ? (newOnlyCenterY / Double(newOnlyCount)) : Double(overlapMaxY)

            let deltaX = avgNewX - avgOldX
            let deltaY = avgNewY - avgOldY
            let verticalCut = abs(deltaX) >= abs(deltaY)

            // Build per-pixel mismatch energy inside overlap box: color L2 + gradient L1.
            var energy = [Float](repeating: -1.0, count: overlapW * overlapH)
            for oy in 0..<overlapH {
                let y = overlapMinY + oy
                let row = y * seamW
                let nextY = min(y + 1, seamH - 1) * seamW
                for ox in 0..<overlapW {
                    let x = overlapMinX + ox
                    let idx = row + x
                    guard owners[idx] >= 0 && currentFrameValid[idx] != 0 else {
                        continue
                    }
                    let c = idx * 3
                    let ar = compositeRGB[c], ag = compositeRGB[c + 1], ab = compositeRGB[c + 2]
                    let br = currentFrameRGB[c], bg = currentFrameRGB[c + 1], bb = currentFrameRGB[c + 2]
                    let dr = ar - br
                    let dg = ag - bg
                    let db = ab - bb
                    let colorCost = sqrt(dr * dr + dg * dg + db * db)

                    // Spatial gradient mismatch strongly discourages cutting across wildlife, branches, or rooflines.
                    // Guard neighbor reads so invalid/out-of-overlap border pixels do not inject artificial spikes.
                    var gradDiffX: Float = 0.0
                    if x + 1 < seamW {
                        let rxIdx = row + (x + 1)
                        if owners[rxIdx] >= 0 && currentFrameValid[rxIdx] != 0 {
                            let rc = rxIdx * 3
                            let gax = (compositeRGB[rc] - ar) + (compositeRGB[rc + 1] - ag) + (compositeRGB[rc + 2] - ab)
                            let gbx = (currentFrameRGB[rc] - br) + (currentFrameRGB[rc + 1] - bg) + (currentFrameRGB[rc + 2] - bb)
                            gradDiffX = abs(gax - gbx)
                        }
                    }

                    var gradDiffY: Float = 0.0
                    if y + 1 < seamH {
                        let byIdx = nextY + x
                        if owners[byIdx] >= 0 && currentFrameValid[byIdx] != 0 {
                            let bc = byIdx * 3
                            let gay = (compositeRGB[bc] - ar) + (compositeRGB[bc + 1] - ag) + (compositeRGB[bc + 2] - ab)
                            let gby = (currentFrameRGB[bc] - br) + (currentFrameRGB[bc + 1] - bg) + (currentFrameRGB[bc + 2] - bb)
                            gradDiffY = abs(gay - gby)
                        }
                    }
                    let gradCost = (gradDiffX + gradDiffY) * 0.22

                    energy[oy * overlapW + ox] = colorCost + gradCost + 0.002
                }
            }

            // Primary solver: 2D non-monotonic Dinic Min-Cut / Max-Flow Graph-Cut!
            if let takeNewMask = solveOverlapGraphCut(
                energy: energy,
                overlapMinX: overlapMinX,
                overlapMinY: overlapMinY,
                overlapW: overlapW,
                overlapH: overlapH,
                seamW: seamW,
                seamH: seamH,
                owners: owners,
                currentFrameValid: currentFrameValid,
                verticalCut: verticalCut,
                newIsPositiveSide: verticalCut ? (deltaX >= 0) : (deltaY >= 0)
            ) {
                for y in by0..<by1 {
                    let rowOffset = y * seamW
                    for x in bx0..<bx1 {
                        let idx = rowOffset + x
                        guard currentFrameValid[idx] != 0 else { continue }
                        let takeNew: Bool
                        if owners[idx] < 0 {
                            takeNew = true
                        } else if x >= overlapMinX && x <= overlapMaxX && y >= overlapMinY && y <= overlapMaxY {
                            takeNew = takeNewMask[(y - overlapMinY) * overlapW + (x - overlapMinX)] != 0
                        } else {
                            takeNew = false
                        }

                        if takeNew {
                            owners[idx] = Int32(frameIdx)
                            let cBase = idx * 3
                            compositeRGB[cBase + 0] = currentFrameRGB[cBase + 0]
                            compositeRGB[cBase + 1] = currentFrameRGB[cBase + 1]
                            compositeRGB[cBase + 2] = currentFrameRGB[cBase + 2]
                        }
                    }
                }
                continue
            }

            // Fallback: 1D monotonic DP seam solver (used only if Graph-Cut hits iteration/degeneracy limits).
            var dpEnergy = [Float](repeating: 1e5, count: overlapW * overlapH)
            for oy in 0..<overlapH {
                for ox in 0..<overlapW {
                    let e = energy[oy * overlapW + ox]
                    guard e >= 0 else { continue }
                    let normPos = verticalCut
                        ? (Double(ox) / Double(max(overlapW - 1, 1)) - 0.5)
                        : (Double(oy) / Double(max(overlapH - 1, 1)) - 0.5)
                    let centerBias = Float(normPos * normPos) * 0.08
                    dpEnergy[oy * overlapW + ox] = e + centerBias
                }
            }

            if verticalCut {
                let seamX = solveVerticalSeamDP(energy: dpEnergy, width: overlapW, height: overlapH)
                let newIsRight = deltaX >= 0

                for y in by0..<by1 {
                    let rowOffset = y * seamW
                    for x in bx0..<bx1 {
                        let idx = rowOffset + x
                        guard currentFrameValid[idx] != 0 else { continue }
                        let takeNew: Bool
                        if owners[idx] < 0 {
                            takeNew = true
                        } else if y >= overlapMinY && y <= overlapMaxY && x >= overlapMinX && x <= overlapMaxX {
                            let cutX = overlapMinX + seamX[y - overlapMinY]
                            takeNew = newIsRight ? (x >= cutX) : (x <= cutX)
                        } else {
                            takeNew = newIsRight ? (Double(x) >= 0.5 * (avgOldX + avgNewX)) : (Double(x) <= 0.5 * (avgOldX + avgNewX))
                        }

                        if takeNew {
                            owners[idx] = Int32(frameIdx)
                            let cBase = idx * 3
                            compositeRGB[cBase + 0] = currentFrameRGB[cBase + 0]
                            compositeRGB[cBase + 1] = currentFrameRGB[cBase + 1]
                            compositeRGB[cBase + 2] = currentFrameRGB[cBase + 2]
                        }
                    }
                }
            } else {
                let seamY = solveHorizontalSeamDP(energy: dpEnergy, width: overlapW, height: overlapH)
                let newIsBelow = deltaY >= 0

                for y in by0..<by1 {
                    let rowOffset = y * seamW
                    for x in bx0..<bx1 {
                        let idx = rowOffset + x
                        guard currentFrameValid[idx] != 0 else { continue }
                        let takeNew: Bool
                        if owners[idx] < 0 {
                            takeNew = true
                        } else if y >= overlapMinY && y <= overlapMaxY && x >= overlapMinX && x <= overlapMaxX {
                            let cutY = overlapMinY + seamY[x - overlapMinX]
                            takeNew = newIsBelow ? (y >= cutY) : (y <= cutY)
                        } else {
                            takeNew = newIsBelow ? (Double(y) >= 0.5 * (avgOldY + avgNewY)) : (Double(y) <= 0.5 * (avgOldY + avgNewY))
                        }

                        if takeNew {
                            owners[idx] = Int32(frameIdx)
                            let cBase = idx * 3
                            compositeRGB[cBase + 0] = currentFrameRGB[cBase + 0]
                            compositeRGB[cBase + 1] = currentFrameRGB[cBase + 1]
                            compositeRGB[cBase + 2] = currentFrameRGB[cBase + 2]
                        }
                    }
                }
            }
        }

        return PanoramaSeamMap(
            width: seamW,
            height: seamH,
            canvasToSeamScaleX: Float(scaleX),
            canvasToSeamScaleY: Float(scaleY),
            owners: owners
        )
    }

    // MARK: - 2D Iterative Dinic Min-Cut / Max-Flow Graph-Cut Solver

    /// Solves the Kwatra-style 2D minimum-cut seam inside the overlap bounding box using flat-array
    /// iterative Dinic max-flow, returning a `UInt8` mask (`0` = keep existing composite, `1` = take new frame).
    ///
    /// Automatically downscales huge overlap boxes to `<= maxGraphCutNodes` so runtime stays `< 25 ms`,
    /// then projects the optimal 2D cut cleanly back to the full overlap grid.
    private static func solveOverlapGraphCut(
        energy: [Float],
        overlapMinX: Int,
        overlapMinY: Int,
        overlapW: Int,
        overlapH: Int,
        seamW: Int,
        seamH: Int,
        owners: [Int32],
        currentFrameValid: [UInt8],
        verticalCut: Bool,
        newIsPositiveSide: Bool
    ) -> [UInt8]? {
        guard overlapW >= 3, overlapH >= 3 else { return nil }

        // Choose integer downscale stride `ds` so `gw * gh <= maxGraphCutNodes`.
        var ds = 1
        while ((overlapW + ds - 1) / ds) * ((overlapH + ds - 1) / ds) > maxGraphCutNodes {
            ds += 1
        }
        let gw = max(2, (overlapW + ds - 1) / ds)
        let gh = max(2, (overlapH + ds - 1) / ds)
        let nodeCount = gw * gh

        var nodeActive = [Bool](repeating: false, count: nodeCount)
        var nodeEnergy = [Float](repeating: 0.0, count: nodeCount)
        var isSource = [Bool](repeating: false, count: nodeCount) // touches existing-only (A)
        var isSink = [Bool](repeating: false, count: nodeCount)   // touches new-only (B)

        // Aggregate overlap energy and detect exact topological A-only / B-only boundary contacts.
        for gy in 0..<gh {
            let oy0 = gy * ds
            let oy1 = min(overlapH, oy0 + ds)
            for gx in 0..<gw {
                let ox0 = gx * ds
                let ox1 = min(overlapW, ox0 + ds)
                let u = gy * gw + gx

                var sumE: Float = 0
                var countE = 0
                var touchesAOnly = false
                var touchesBOnly = false

                for oy in oy0..<oy1 {
                    let y = overlapMinY + oy
                    for ox in ox0..<ox1 {
                        let e = energy[oy * overlapW + ox]
                        guard e >= 0 else { continue }
                        sumE += e
                        countE += 1

                        let x = overlapMinX + ox
                        // Check 4-neighbors in global seam map for exclusive A or exclusive B borders.
                        if x > 0 {
                            let ni = y * seamW + (x - 1)
                            if owners[ni] >= 0 && currentFrameValid[ni] == 0 { touchesAOnly = true }
                            if owners[ni] < 0 && currentFrameValid[ni] != 0 { touchesBOnly = true }
                        }
                        if x + 1 < seamW {
                            let ni = y * seamW + (x + 1)
                            if owners[ni] >= 0 && currentFrameValid[ni] == 0 { touchesAOnly = true }
                            if owners[ni] < 0 && currentFrameValid[ni] != 0 { touchesBOnly = true }
                        }
                        if y > 0 {
                            let ni = (y - 1) * seamW + x
                            if owners[ni] >= 0 && currentFrameValid[ni] == 0 { touchesAOnly = true }
                            if owners[ni] < 0 && currentFrameValid[ni] != 0 { touchesBOnly = true }
                        }
                        if y + 1 < seamH {
                            let ni = (y + 1) * seamW + x
                            if owners[ni] >= 0 && currentFrameValid[ni] == 0 { touchesAOnly = true }
                            if owners[ni] < 0 && currentFrameValid[ni] != 0 { touchesBOnly = true }
                        }
                    }
                }

                guard countE > 0 else { continue }
                nodeActive[u] = true
                nodeEnergy[u] = sumE / Float(countE)

                // Never constrain a junction pixel touching BOTH A-only and B-only to both terminals.
                if touchesAOnly && !touchesBOnly {
                    isSource[u] = true
                } else if touchesBOnly && !touchesAOnly {
                    isSink[u] = true
                }
            }
        }

        // Verify both terminals exist; if an overlap lies strictly inside one frame, seed outer edges cleanly.
        var hasSource = isSource.contains(true)
        var hasSink = isSink.contains(true)
        if !hasSource || !hasSink {
            if verticalCut {
                for gy in 0..<gh {
                    let leftU = gy * gw
                    let rightU = gy * gw + (gw - 1)
                    if nodeActive[leftU] && !isSink[leftU] && !isSource[leftU] {
                        if newIsPositiveSide { isSource[leftU] = true; hasSource = true }
                        else { isSink[leftU] = true; hasSink = true }
                    }
                    if nodeActive[rightU] && !isSink[rightU] && !isSource[rightU] {
                        if newIsPositiveSide { isSink[rightU] = true; hasSink = true }
                        else { isSource[rightU] = true; hasSource = true }
                    }
                }
            } else {
                for gx in 0..<gw {
                    let topU = gx
                    let botU = (gh - 1) * gw + gx
                    if nodeActive[topU] && !isSink[topU] && !isSource[topU] {
                        if newIsPositiveSide { isSource[topU] = true; hasSource = true }
                        else { isSink[topU] = true; hasSink = true }
                    }
                    if nodeActive[botU] && !isSink[botU] && !isSource[botU] {
                        if newIsPositiveSide { isSink[botU] = true; hasSink = true }
                        else { isSource[botU] = true; hasSource = true }
                    }
                }
            }
        }
        guard hasSource && hasSink else { return nil }

        // Flat 4-connected residual capacities: dir 0=Right(+1), 1=Left(-1), 2=Down(+gw), 3=Up(-gw).
        var capR = [Int32](repeating: 0, count: nodeCount)
        var capL = [Int32](repeating: 0, count: nodeCount)
        var capD = [Int32](repeating: 0, count: nodeCount)
        var capU = [Int32](repeating: 0, count: nodeCount)

        let energyScale: Float = 1800.0
        for gy in 0..<gh {
            let row = gy * gw
            for gx in 0..<gw {
                let u = row + gx
                guard nodeActive[u] else { continue }
                let eu = nodeEnergy[u]

                // Mild border-proximity multiplier encourages seams away from raw overlap borders in flat sky.
                let nx = Double(gx) / Double(max(gw - 1, 1)) - 0.5
                let ny = Double(gy) / Double(max(gh - 1, 1)) - 0.5
                let borderFactor = 1.0 + 0.35 * Float(verticalCut ? (nx * nx) : (ny * ny))

                if gx + 1 < gw {
                    let v = u + 1
                    if nodeActive[v] {
                        let rawCap = (eu + nodeEnergy[v]) * borderFactor * energyScale
                        let clampedCap = rawCap.isFinite ? max(1.0, min(50_000.0, rawCap.rounded())) : 50_000.0
                        let c = Int32(clampedCap)
                        capR[u] = c
                        capL[v] = c
                    }
                }
                if gy + 1 < gh {
                    let v = u + gw
                    if nodeActive[v] {
                        let rawCap = (eu + nodeEnergy[v]) * borderFactor * energyScale
                        let clampedCap = rawCap.isFinite ? max(1.0, min(50_000.0, rawCap.rounded())) : 50_000.0
                        let c = Int32(clampedCap)
                        capD[u] = c
                        capU[v] = c
                    }
                }
            }
        }

        // Pre-collect source node indices for fast BFS/DFS seeding.
        var sourceNodes: [Int] = []
        sourceNodes.reserveCapacity(gw + gh)
        for u in 0..<nodeCount where isSource[u] {
            sourceNodes.append(u)
        }

        var level = [Int32](repeating: -1, count: nodeCount)
        var queue = [Int](repeating: 0, count: nodeCount)
        var iter = [UInt8](repeating: 0, count: nodeCount)
        var pathNodes: [Int] = []
        var pathDirs: [UInt8] = []
        pathNodes.reserveCapacity(gw + gh)
        pathDirs.reserveCapacity(gw + gh)

        @inline(__always)
        func neighbor(_ u: Int, _ dir: UInt8) -> Int {
            switch dir {
            case 0: return u + 1
            case 1: return u - 1
            case 2: return u + gw
            default: return u - gw
            }
        }

        @inline(__always)
        func opposite(_ dir: UInt8) -> UInt8 {
            dir ^ 1
        }

        var converged = false
        let maxPhases = 96

        for _ in 0..<maxPhases {
            // 1. BFS from all Source boundary nodes to build shortest augmenting level graph.
            for i in 0..<nodeCount { level[i] = -1 }
            var qHead = 0
            var qTail = 0
            for s in sourceNodes {
                level[s] = 0
                queue[qTail] = s
                qTail += 1
            }

            var reachedSink = false
            while qHead < qTail {
                let u = queue[qHead]
                qHead += 1
                let nextLvl = level[u] + 1

                if capR[u] > 0 {
                    let v = u + 1
                    if level[v] == -1 {
                        level[v] = nextLvl
                        if isSink[v] { reachedSink = true } else { queue[qTail] = v; qTail += 1 }
                    }
                }
                if capL[u] > 0 {
                    let v = u - 1
                    if level[v] == -1 {
                        level[v] = nextLvl
                        if isSink[v] { reachedSink = true } else { queue[qTail] = v; qTail += 1 }
                    }
                }
                if capD[u] > 0 {
                    let v = u + gw
                    if level[v] == -1 {
                        level[v] = nextLvl
                        if isSink[v] { reachedSink = true } else { queue[qTail] = v; qTail += 1 }
                    }
                }
                if capU[u] > 0 {
                    let v = u - gw
                    if level[v] == -1 {
                        level[v] = nextLvl
                        if isSink[v] { reachedSink = true } else { queue[qTail] = v; qTail += 1 }
                    }
                }
            }

            if !reachedSink {
                converged = true
                break
            }

            // 2. Iterative Dinic blocking-flow DFS (zero recursion, current-arc pruning).
            for i in 0..<nodeCount { iter[i] = 0 }

            for s in sourceNodes {
                while iter[s] < 4 {
                    pathNodes.removeAll(keepingCapacity: true)
                    pathDirs.removeAll(keepingCapacity: true)
                    pathNodes.append(s)

                    var foundPath = false
                    while let u = pathNodes.last {
                        if isSink[u] {
                            foundPath = true
                            break
                        }
                        var advanced = false
                        while iter[u] < 4 {
                            let d = iter[u]
                            let cap: Int32
                            switch d {
                            case 0: cap = capR[u]
                            case 1: cap = capL[u]
                            case 2: cap = capD[u]
                            default: cap = capU[u]
                            }
                            if cap > 0 {
                                let v = neighbor(u, d)
                                if level[v] == level[u] + 1 {
                                    pathDirs.append(d)
                                    pathNodes.append(v)
                                    advanced = true
                                    break
                                }
                            }
                            iter[u] += 1
                        }
                        if !advanced {
                            level[u] = -2 // Dead-end node in this phase.
                            pathNodes.removeLast()
                            if !pathDirs.isEmpty {
                                let prevDir = pathDirs.removeLast()
                                if let parent = pathNodes.last {
                                    iter[parent] = prevDir + 1
                                }
                            }
                        }
                    }

                    guard foundPath, !pathDirs.isEmpty else { break }

                    var bottle = Int32.max
                    for k in 0..<pathDirs.count {
                        let u = pathNodes[k]
                        let c: Int32
                        switch pathDirs[k] {
                        case 0: c = capR[u]
                        case 1: c = capL[u]
                        case 2: c = capD[u]
                        default: c = capU[u]
                        }
                        if c < bottle { bottle = c }
                    }
                    guard bottle > 0 else { break }

                    for k in 0..<pathDirs.count {
                        let u = pathNodes[k]
                        let v = pathNodes[k + 1]
                        let d = pathDirs[k]
                        let opp = opposite(d)
                        switch d {
                        case 0: capR[u] -= bottle
                        case 1: capL[u] -= bottle
                        case 2: capD[u] -= bottle
                        default: capU[u] -= bottle
                        }
                        switch opp {
                        case 0: capR[v] += bottle
                        case 1: capL[v] += bottle
                        case 2: capD[v] += bottle
                        default: capU[v] += bottle
                        }
                    }
                }
            }
        }

        guard converged else { return nil }

        // Extract final S/T cut: level[u] >= 0 => S-side (keep existing A -> 0), level[u] < 0 => T-side (take new B -> 1).
        var resultMask = [UInt8](repeating: 0, count: overlapW * overlapH)
        for oy in 0..<overlapH {
            let gy = min(gh - 1, oy / ds)
            let rowOut = oy * overlapW
            let rowG = gy * gw
            for ox in 0..<overlapW {
                guard energy[rowOut + ox] >= 0 else { continue }
                let gx = min(gw - 1, ox / ds)
                let u = rowG + gx
                resultMask[rowOut + ox] = (level[u] >= 0) ? 0 : 1
            }
        }
        return resultMask
    }

    // MARK: - Fallback Dynamic Programming Seam Solvers

    private static func solveVerticalSeamDP(energy: [Float], width w: Int, height h: Int) -> [Int] {
        guard w > 1, h > 0 else { return [Int](repeating: 0, count: max(h, 1)) }
        var dp = [Float](repeating: 0, count: w * h)
        var back = [Int8](repeating: 0, count: w * h)

        for x in 0..<w {
            dp[x] = energy[x]
        }

        let diagPenalty: Float = 0.015
        for y in 1..<h {
            let row = y * w
            let prevRow = (y - 1) * w
            for x in 0..<w {
                var bestCost = dp[prevRow + x]
                var bestDir: Int8 = 0
                if x > 0 {
                    let cLeft = dp[prevRow + x - 1] + diagPenalty
                    if cLeft < bestCost {
                        bestCost = cLeft
                        bestDir = -1
                    }
                }
                if x + 1 < w {
                    let cRight = dp[prevRow + x + 1] + diagPenalty
                    if cRight < bestCost {
                        bestCost = cRight
                        bestDir = 1
                    }
                }
                dp[row + x] = energy[row + x] + bestCost
                back[row + x] = bestDir
            }
        }

        var bestEndX = w / 2
        var bestEndCost = Float.greatestFiniteMagnitude
        let lastRow = (h - 1) * w
        for x in 0..<w {
            if dp[lastRow + x] < bestEndCost {
                bestEndCost = dp[lastRow + x]
                bestEndX = x
            }
        }

        var path = [Int](repeating: bestEndX, count: h)
        var curX = bestEndX
        for y in stride(from: h - 1, through: 1, by: -1) {
            curX = max(0, min(w - 1, curX + Int(back[y * w + curX])))
            path[y - 1] = curX
        }
        return path
    }

    private static func solveHorizontalSeamDP(energy: [Float], width w: Int, height h: Int) -> [Int] {
        guard h > 1, w > 0 else { return [Int](repeating: 0, count: max(w, 1)) }
        var dp = [Float](repeating: 0, count: w * h)
        var back = [Int8](repeating: 0, count: w * h)

        for y in 0..<h {
            dp[y * w] = energy[y * w]
        }

        let diagPenalty: Float = 0.015
        for x in 1..<w {
            for y in 0..<h {
                var bestCost = dp[y * w + (x - 1)]
                var bestDir: Int8 = 0
                if y > 0 {
                    let cUp = dp[(y - 1) * w + (x - 1)] + diagPenalty
                    if cUp < bestCost {
                        bestCost = cUp
                        bestDir = -1
                    }
                }
                if y + 1 < h {
                    let cDown = dp[(y + 1) * w + (x - 1)] + diagPenalty
                    if cDown < bestCost {
                        bestCost = cDown
                        bestDir = 1
                    }
                }
                dp[y * w + x] = energy[y * w + x] + bestCost
                back[y * w + x] = bestDir
            }
        }

        var bestEndY = h / 2
        var bestEndCost = Float.greatestFiniteMagnitude
        for y in 0..<h {
            let cost = dp[y * w + (w - 1)]
            if cost < bestEndCost {
                bestEndCost = cost
                bestEndY = y
            }
        }

        var path = [Int](repeating: bestEndY, count: w)
        var curY = bestEndY
        for x in stride(from: w - 1, through: 1, by: -1) {
            curY = max(0, min(h - 1, curY + Int(back[curY * w + x])))
            path[x - 1] = curY
        }
        return path
    }
}
