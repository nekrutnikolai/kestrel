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
}

/// Minimum-energy dynamic-programming seam finder across panorama overlap regions.
///
/// Evaluates photometric color + spatial gradient mismatch energy in overlap zones and computes
/// optimal boundary cuts (Efros–Freeman / Avidan–Shamir style DP) so seams steer cleanly around
/// high-contrast objects, moving foliage, or wildlife.
internal enum PanoramaSeamFinder {
    /// Computes the global minimum-energy seam ownership map for all frames in `layout`.
    ///
    /// Args:
    ///   proxies: Downscaled linear RGBA source frames matching `layout.frames`.
    ///   layout: Resolved panorama canvas geometry (with gain scalars already populated).
    ///   maxSeamDimension: Maximum width/height of the global seam optimization grid (default `1280`).
    ///
    /// Returns:
    ///   A `PanoramaSeamMap` covering the entire output canvas.
    ///
    /// Throws:
    ///   `CancellationError` if the active task is cancelled.
    static func computeSeamMap(
        proxies: [PanoramaLinearImage],
        layout: PanoramaCanvasLayout,
        maxSeamDimension: Int = 1280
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
        // Process frames in outward order from the anchor (or sweep order) to keep seams balanced.
        let orderedIndices = Array(0..<count)

        var currentFrameRGB = [Float](repeating: 0, count: pixelCount * 3)
        var currentFrameValid = [UInt8](repeating: 0, count: pixelCount)

        for frameIdx in orderedIndices {
            try Task.checkCancellation()
            let frame = layout.frames[frameIdx]
            let proxy = proxies[frameIdx]
            let gain = frame.linearGain

            // Reset frame scratch buffers only within the frame's projected seam bounding box.
            let bx0 = max(0, Int(floor(frame.canvasBounds.minX * scaleX)) - 1)
            let by0 = max(0, Int(floor(frame.canvasBounds.minY * scaleY)) - 1)
            let bx1 = min(seamW, Int(ceil(frame.canvasBounds.maxX * scaleX)) + 1)
            let by1 = min(seamH, Int(ceil(frame.canvasBounds.maxY * scaleY)) + 1)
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

                    currentFrameValid[idx] = 1
                    let cBase = idx * 3
                    currentFrameRGB[cBase + 0] = max(0, sample.x * gain.x)
                    currentFrameRGB[cBase + 1] = max(0, sample.y * gain.y)
                    currentFrameRGB[cBase + 2] = max(0, sample.z * gain.z)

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

            // Build per-pixel mismatch energy inside overlap box: color L2 + 0.5 * gradient L2.
            var energy = [Float](repeating: 1e5, count: overlapW * overlapH)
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

                    // Gradient mismatch penalizes slicing across edges (trees, birds, buildings).
                    let rxIdx = row + min(x + 1, seamW - 1)
                    let byIdx = nextY + x
                    let rc = rxIdx * 3
                    let bc = byIdx * 3

                    let gax = (compositeRGB[rc] - ar) + (compositeRGB[rc + 1] - ag) + (compositeRGB[rc + 2] - ab)
                    let gay = (compositeRGB[bc] - ar) + (compositeRGB[bc + 1] - ag) + (compositeRGB[bc + 2] - ab)
                    let gbx = (currentFrameRGB[rc] - br) + (currentFrameRGB[rc + 1] - bg) + (currentFrameRGB[rc + 2] - bb)
                    let gby = (currentFrameRGB[bc] - br) + (currentFrameRGB[bc + 1] - bg) + (currentFrameRGB[bc + 2] - bb)
                    let gradCost = (abs(gax - gbx) + abs(gay - gby)) * 0.18

                    // Mild centering bias keeps seam away from raw frame borders inside uniform skies.
                    let normPos = verticalCut
                        ? (Double(ox) / Double(max(overlapW - 1, 1)) - 0.5)
                        : (Double(oy) / Double(max(overlapH - 1, 1)) - 0.5)
                    let centerBias = Float(normPos * normPos) * 0.08

                    energy[oy * overlapW + ox] = colorCost + gradCost + centerBias
                }
            }

            if verticalCut {
                // Dynamic programming minimum-energy vertical seam x*(y) from top to bottom.
                let seamX = solveVerticalSeamDP(energy: energy, width: overlapW, height: overlapH)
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
                // Dynamic programming minimum-energy horizontal seam y*(x) from left to right.
                let seamY = solveHorizontalSeamDP(energy: energy, width: overlapW, height: overlapH)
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

    // MARK: - Dynamic Programming Seam Solvers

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

        // Backtrack minimum-energy path from bottom row upward.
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
