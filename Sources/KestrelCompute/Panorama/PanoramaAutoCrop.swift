import CoreGraphics
import Foundation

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
