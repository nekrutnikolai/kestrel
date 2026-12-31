import CoreGraphics
import Foundation
import simd

/// Diagnostic renderer producing Kestrel's **Panorama Alignment & Matched-Features Map**
/// (`PanoramaResult.alignmentMapImage`), matching the visual language of Kestrel's Focus Stack
/// Coverage Map (Turbo spectral palette).
///
/// Renders in `< 25 ms` and `< 25 MB` RAM (`<= 2800 px` longest edge):
/// 1. Dimmed (`~42%` luminance), gently desaturated stitched panorama base respecting the exact
///    same Boundary Warp and Auto-Crop coordinate transforms as `stitchedImage`.
/// 2. Per-frame translucent Turbo spectral ownership tint + crisp `2 px` Graph-Cut seam lines.
/// 3. Dashed/thin warped 3D camera frame boundary footprints.
/// 4. Glowing matched RANSAC inlier alignment keypoints with correspondence ticks.
internal enum PanoramaAlignmentMapRenderer {
    /// Longest-edge resolution cap for the diagnostic overlay (`<= 2800 px` keeps RAM `< 24 MB`).
    private static let maxOverlayDimension: Int = 2800
    /// Maximum keypoint glyphs drawn so ultra-dense panoramas remain legible (full count is still reported).
    private static let maxDrawnMarkers: Int = 640

    /// Renders the diagnostic alignment & feature-match overlay image and counts total inlier matches.
    ///
    /// Args:
    ///   stitchedImage: Final stitched (and optionally boundary-warped / auto-cropped) panorama `CGImage`.
    ///   layout: Resolved panorama canvas layout (in pre-warp, pre-crop canvas coordinates).
    ///   seamMap: Global Graph-Cut seam ownership map.
    ///   registration: Global registration result containing matched RANSAC inlier correspondences.
    ///   boundaryWarpField: Optional `PanoramaBoundaryWarpField` applied before auto-crop.
    ///   cropOrigin: Top-left `(cropX, cropY)` offset applied during optional auto-crop (`.zero` when uncropped).
    ///
    /// Returns:
    ///   Tuple `(image, matchedFeatureCount)` where `image` is a Display P3 diagnostic `CGImage`
    ///   and `matchedFeatureCount` is the total number of RANSAC inlier feature matches.
    static func render(
        stitchedImage: CGImage,
        layout: PanoramaCanvasLayout,
        seamMap: PanoramaSeamMap,
        registration: GlobalRegistrationResult,
        boundaryWarpField: PanoramaBoundaryWarpField?,
        cropOrigin: CGPoint
    ) -> (image: CGImage?, matchedFeatureCount: Int) {
        let allMatches: [PanoramaFeatureMatch] = registration.pairwiseEdges.flatMap(\.inlierMatches)
        let matchedCount = allMatches.count

        let rendered: CGImage? = autoreleasepool {
            let finalW = stitchedImage.width
            let finalH = stitchedImage.height
            guard finalW > 0, finalH > 0 else { return nil }

            let longest = max(finalW, finalH)
            let scale = longest > maxOverlayDimension
                ? Double(maxOverlayDimension) / Double(longest)
                : 1.0
            let mapW = max(32, Int((Double(finalW) * scale).rounded()))
            let mapH = max(32, Int((Double(finalH) * scale).rounded()))

            let colorSpace = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
            let bitmapInfo = CGBitmapInfo(
                rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            )
            var rgba = [UInt8](repeating: 0, count: mapW * mapH * 4)

            let frameCount = max(1, layout.frames.count)
            let palette: [SIMD3<Float>] = (0..<frameCount).map { idx in
                turboPaletteColor(index: idx, totalCount: frameCount)
            }

            let mapToFinalX = Double(finalW) / Double(mapW)
            let mapToFinalY = Double(finalH) / Double(mapH)
            let finalToMapX = Double(mapW) / Double(finalW)
            let finalToMapY = Double(mapH) / Double(finalH)
            let cropX = Double(cropOrigin.x)
            let cropY = Double(cropOrigin.y)

            // 1. Rasterize downscaled stitched panorama into RGBA8 buffer.
            let drewBase: Bool = rgba.withUnsafeMutableBytes { buf in
                guard let base = buf.baseAddress,
                      let ctx = CGContext(
                          data: base,
                          width: mapW,
                          height: mapH,
                          bitsPerComponent: 8,
                          bytesPerRow: mapW * 4,
                          space: colorSpace,
                          bitmapInfo: bitmapInfo.rawValue
                      ) else {
                    return false
                }
                ctx.setFillColor(red: 0.043, green: 0.055, blue: 0.078, alpha: 1.0)
                ctx.fill(CGRect(x: 0, y: 0, width: mapW, height: mapH))
                ctx.interpolationQuality = .medium
                ctx.draw(stitchedImage, in: CGRect(x: 0, y: 0, width: mapW, height: mapH))
                return true
            }
            guard drewBase else { return nil }

            // 2. Compute per-pixel owner grid at map resolution for fast ownership tint + crisp 2 px seam lines.
            var mapOwners = [Int32](repeating: -1, count: mapW * mapH)
            for my in 0..<mapH {
                let warpedY = (Double(my) + 0.5) * mapToFinalY + cropY
                let rowOff = my * mapW
                for mx in 0..<mapW {
                    let warpedX = (Double(mx) + 0.5) * mapToFinalX + cropX
                    let canvasPt: SIMD2<Double>
                    if let field = boundaryWarpField {
                        canvasPt = field.inverseMap(dstX: warpedX, dstY: warpedY)
                    } else {
                        canvasPt = SIMD2<Double>(warpedX, warpedY)
                    }
                    if canvasPt.x >= 0, canvasPt.y >= 0,
                       canvasPt.x < Double(layout.canvasWidth),
                       canvasPt.y < Double(layout.canvasHeight) {
                        mapOwners[rowOff + mx] = seamMap.ownerAt(canvasX: canvasPt.x, canvasY: canvasPt.y)
                    }
                }
            }

            // 3. Dim & slightly desaturate base (~42% luma), apply translucent Turbo ownership tint,
            //    and draw crisp 2 px Graph-Cut seam lines where frame ownership transitions.
            let inv255: Float = 1.0 / 255.0
            rgba.withUnsafeMutableBufferPointer { px in
                mapOwners.withUnsafeBufferPointer { owners in
                    for my in 0..<mapH {
                        let row = my * mapW
                        let yPrev = max(0, my - 1) * mapW
                        let yNext = min(mapH - 1, my + 1) * mapW
                        let yPrev2 = max(0, my - 2) * mapW
                        let yNext2 = min(mapH - 1, my + 2) * mapW

                        for mx in 0..<mapW {
                            let idx = row + mx
                            let base = idx * 4
                            let r0 = Float(px[base + 0]) * inv255
                            let g0 = Float(px[base + 1]) * inv255
                            let b0 = Float(px[base + 2]) * inv255

                            // Dim to ~42% luminance with gentle desaturation so overlays pop cleanly.
                            let luma = 0.2126 * r0 + 0.7152 * g0 + 0.0722 * b0
                            var dr = (0.65 * luma + 0.35 * r0) * 0.42
                            var dg = (0.65 * luma + 0.35 * g0) * 0.42
                            var db = (0.65 * luma + 0.35 * b0) * 0.42

                            let own = Int(owners[idx])
                            if own >= 0 && own < frameCount {
                                let tint = palette[own]
                                // Translucent spectral frame-ownership wash (20% tint).
                                let tintAlpha: Float = 0.20
                                dr = dr * (1.0 - tintAlpha) + tint.x * tintAlpha
                                dg = dg * (1.0 - tintAlpha) + tint.y * tintAlpha
                                db = db * (1.0 - tintAlpha) + tint.z * tintAlpha

                                // Detect Graph-Cut seam transitions within 1-2 px radius for a crisp 2 px line.
                                let xL = max(0, mx - 1)
                                let xR = min(mapW - 1, mx + 1)
                                let n1 = owners[row + xL]
                                let n2 = owners[row + xR]
                                let n3 = owners[yPrev + mx]
                                let n4 = owners[yNext + mx]
                                let isCoreSeam = (n1 >= 0 && n1 != Int32(own))
                                    || (n2 >= 0 && n2 != Int32(own))
                                    || (n3 >= 0 && n3 != Int32(own))
                                    || (n4 >= 0 && n4 != Int32(own))

                                if isCoreSeam {
                                    // Crisp bright white-gold / spectral seam core.
                                    dr = min(1.0, 0.78 + 0.22 * tint.x)
                                    dg = min(1.0, 0.86 + 0.14 * tint.y)
                                    db = min(1.0, 0.92 + 0.08 * tint.z)
                                } else {
                                    let xL2 = max(0, mx - 2)
                                    let xR2 = min(mapW - 1, mx + 2)
                                    let h1 = owners[row + xL2]
                                    let h2 = owners[row + xR2]
                                    let h3 = owners[yPrev2 + mx]
                                    let h4 = owners[yNext2 + mx]
                                    let isHalo = (h1 >= 0 && h1 != Int32(own))
                                        || (h2 >= 0 && h2 != Int32(own))
                                        || (h3 >= 0 && h3 != Int32(own))
                                        || (h4 >= 0 && h4 != Int32(own))
                                    if isHalo {
                                        // Subtle dark outer halo sharpens the 2 px Graph-Cut seam line.
                                        dr *= 0.45
                                        dg *= 0.45
                                        db *= 0.45
                                    }
                                }
                            }

                            px[base + 0] = UInt8(max(0, min(255, Int((dr * 255.0).rounded()))))
                            px[base + 1] = UInt8(max(0, min(255, Int((dg * 255.0).rounded()))))
                            px[base + 2] = UInt8(max(0, min(255, Int((db * 255.0).rounded()))))
                            px[base + 3] = 255
                        }
                    }
                }
            }

            // Helper projecting pre-warp panorama canvas coordinates into top-left overlay map coordinates.
            @inline(__always)
            func projectCanvasToMap(_ canvasPt: SIMD2<Double>) -> CGPoint {
                let warped: SIMD2<Double>
                if let field = boundaryWarpField {
                    warped = field.forwardMap(srcX: canvasPt.x, srcY: canvasPt.y)
                } else {
                    warped = canvasPt
                }
                return CGPoint(
                    x: (warped.x - cropX) * finalToMapX,
                    y: (warped.y - cropY) * finalToMapY
                )
            }

            // 4. Draw crisp vector overlays (warped 3D frame footprints + matched RANSAC inlier keypoints).
            return rgba.withUnsafeMutableBytes { buf -> CGImage? in
                guard let base = buf.baseAddress,
                      let ctx = CGContext(
                          data: base,
                          width: mapW,
                          height: mapH,
                          bitsPerComponent: 8,
                          bytesPerRow: mapW * 4,
                          space: colorSpace,
                          bitmapInfo: bitmapInfo.rawValue
                      ) else {
                    return nil
                }

                // Flip CTM to match top-left image coordinate system identically.
                ctx.translateBy(x: 0, y: CGFloat(mapH))
                ctx.scaleBy(x: 1.0, y: -1.0)
                ctx.setAllowsAntialiasing(true)
                ctx.setShouldAntialias(true)

                let baseStroke = CGFloat(max(1.25, min(2.4, Double(max(mapW, mapH)) / 1000.0)))

                // 4a. Dashed warped 3D frame boundary outlines.
                for frame in layout.frames {
                    let accent = palette[frame.index % frameCount]
                    let path = buildFrameOutlinePath(
                        frame: frame,
                        layout: layout,
                        projectToMap: projectCanvasToMap
                    )
                    guard !path.isEmpty else { continue }

                    // Subtle dark backing stroke for contrast over bright clouds.
                    ctx.saveGState()
                    ctx.addPath(path)
                    ctx.setStrokeColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 0.45)
                    ctx.setLineWidth(baseStroke + 1.4)
                    ctx.setLineDash(phase: 0, lengths: [7.0, 5.0])
                    ctx.strokePath()
                    ctx.restoreGState()

                    // Bright Turbo-colored dashed outline.
                    ctx.saveGState()
                    ctx.addPath(path)
                    ctx.setStrokeColor(
                        red: CGFloat(min(1.0, accent.x * 1.15)),
                        green: CGFloat(min(1.0, accent.y * 1.15)),
                        blue: CGFloat(min(1.0, accent.z * 1.15)),
                        alpha: 0.88
                    )
                    ctx.setLineWidth(baseStroke)
                    ctx.setLineDash(phase: 0, lengths: [7.0, 5.0])
                    ctx.strokePath()
                    ctx.restoreGState()
                }

                // 4b. Matched RANSAC inlier feature keypoints & alignment correspondence ticks.
                if !allMatches.isEmpty {
                    let markerRadius = CGFloat(max(2.6, min(4.2, Double(max(mapW, mapH)) / 620.0)))
                    let strideStep = max(1, (allMatches.count + maxDrawnMarkers - 1) / maxDrawnMarkers)
                    let mapBounds = CGRect(x: -16, y: -16, width: CGFloat(mapW + 32), height: CGFloat(mapH + 32))
                    let maxTickLen = CGFloat(max(mapW, mapH)) * 0.12

                    var idx = 0
                    while idx < allMatches.count {
                        let m = allMatches[idx]
                        idx += strideStep

                        guard m.fromIndex >= 0, m.fromIndex < layout.frames.count,
                              m.toIndex >= 0, m.toIndex < layout.frames.count else {
                            continue
                        }
                        let fromFrame = layout.frames[m.fromIndex]
                        let toFrame = layout.frames[m.toIndex]

                        guard let cFrom = PanoramaProjectionSolver.forwardProjectToCanvas(
                            sx: m.fromPoint.x, sy: m.fromPoint.y, frame: fromFrame, layout: layout
                        ),
                              let cTo = PanoramaProjectionSolver.forwardProjectToCanvas(
                                sx: m.toPoint.x, sy: m.toPoint.y, frame: toFrame, layout: layout
                              ) else {
                            continue
                        }

                        let pFrom = projectCanvasToMap(cFrom)
                        let pTo = projectCanvasToMap(cTo)
                        let mid = CGPoint(x: 0.5 * (pFrom.x + pTo.x), y: 0.5 * (pFrom.y + pTo.y))
                        guard mapBounds.contains(mid) else { continue }

                        // Bright spectral cyan/gold accent blended with source frame hue.
                        let accent = palette[m.fromIndex % frameCount]
                        let glowR = CGFloat(min(1.0, 0.28 + 0.72 * accent.x))
                        let glowG = CGFloat(min(1.0, 0.58 + 0.42 * accent.y))
                        let glowB = CGFloat(min(1.0, 0.62 + 0.38 * accent.z))

                        // Draw alignment correspondence vector/tick connecting matched feature pair.
                        let dx = pTo.x - pFrom.x
                        let dy = pTo.y - pFrom.y
                        let dist = hypot(dx, dy)
                        if dist > 1.2 && dist < maxTickLen {
                            ctx.setStrokeColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 0.60)
                            ctx.setLineWidth(2.4)
                            ctx.move(to: pFrom)
                            ctx.addLine(to: pTo)
                            ctx.strokePath()

                            ctx.setStrokeColor(red: 0.42, green: 0.96, blue: 1.0, alpha: 0.92)
                            ctx.setLineWidth(1.25)
                            ctx.move(to: pFrom)
                            ctx.addLine(to: pTo)
                            ctx.strokePath()
                        } else {
                            // Tightly locked (< 1.2 px residual): draw crisp subtle crosshair ticks around keypoint.
                            let tick = markerRadius + 2.4
                            ctx.setStrokeColor(red: 0.40, green: 0.95, blue: 1.0, alpha: 0.55)
                            ctx.setLineWidth(1.0)
                            ctx.move(to: CGPoint(x: mid.x - tick, y: mid.y))
                            ctx.addLine(to: CGPoint(x: mid.x + tick, y: mid.y))
                            ctx.move(to: CGPoint(x: mid.x, y: mid.y - tick))
                            ctx.addLine(to: CGPoint(x: mid.x, y: mid.y + tick))
                            ctx.strokePath()
                        }

                        // Dark outer halo ring for crisp legibility on sky/snow/foliage.
                        let haloR = markerRadius + 1.35
                        ctx.setFillColor(red: 0.02, green: 0.03, blue: 0.05, alpha: 0.80)
                        ctx.fillEllipse(in: CGRect(
                            x: mid.x - haloR,
                            y: mid.y - haloR,
                            width: haloR * 2.0,
                            height: haloR * 2.0
                        ))

                        // Glowing spectral/cyan keypoint circle.
                        ctx.setFillColor(red: glowR, green: glowG, blue: glowB, alpha: 0.96)
                        ctx.fillEllipse(in: CGRect(
                            x: mid.x - markerRadius,
                            y: mid.y - markerRadius,
                            width: markerRadius * 2.0,
                            height: markerRadius * 2.0
                        ))

                        // Pinpoint bright white center dot.
                        let coreR = markerRadius * 0.40
                        ctx.setFillColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.95)
                        ctx.fillEllipse(in: CGRect(
                            x: mid.x - coreR,
                            y: mid.y - coreR,
                            width: coreR * 2.0,
                            height: coreR * 2.0
                        ))
                    }
                }

                return ctx.makeImage()
            }
        }

        return (rendered, matchedCount)
    }

    // MARK: - Helpers

    /// Evaluates the Turbo spectral palette polynomial matching Kestrel's Focus Stack Coverage Map.
    private static func turboPaletteColor(index: Int, totalCount: Int) -> SIMD3<Float> {
        let denom = Float(max(totalCount, 2) - 1)
        let t: Float = (totalCount <= 1) ? 0.5 : (0.06 + 0.88 * (Float(index) / denom))
        let x = max(0.0, min(1.0, t))
        let c0 = SIMD3<Float>(0.11408901, 0.06288341, 0.22483372)
        let c1 = SIMD3<Float>(6.71641950, 3.18228675, 7.57158159)
        let c2 = SIMD3<Float>(-66.0940236, -4.9279827, -10.0943937)
        let c3 = SIMD3<Float>(228.766079, 25.0498669, -91.5410533)
        let c4 = SIMD3<Float>(-334.835156, -69.3174971, 288.585885)
        let c5 = SIMD3<Float>(218.763722, 67.5215057, -305.204578)
        let c6 = SIMD3<Float>(-52.8890348, -21.5452736, 110.517464)
        let col = c0 + x * (c1 + x * (c2 + x * (c3 + x * (c4 + x * (c5 + x * c6)))))
        return simd_clamp(col, SIMD3<Float>.zero, SIMD3<Float>(1, 1, 1))
    }

    private static func buildFrameOutlinePath(
        frame: PanoramaFrameGeometry,
        layout: PanoramaCanvasLayout,
        projectToMap: (SIMD2<Double>) -> CGPoint
    ) -> CGPath {
        let path = CGMutablePath()
        let w = Double(frame.sourceWidth)
        let h = Double(frame.sourceHeight)
        let steps = 28

        var perimeter: [SIMD2<Double>] = []
        perimeter.reserveCapacity(steps * 4)
        for i in 0..<steps { perimeter.append(SIMD2<Double>(w * Double(i) / Double(steps), 0.0)) }
        for i in 0..<steps { perimeter.append(SIMD2<Double>(w, h * Double(i) / Double(steps))) }
        for i in 0..<steps { perimeter.append(SIMD2<Double>(w * (1.0 - Double(i) / Double(steps)), h)) }
        for i in 0..<steps { perimeter.append(SIMD2<Double>(0.0, h * (1.0 - Double(i) / Double(steps)))) }

        var started = false
        var prevCanvasPt: SIMD2<Double>?
        let maxJump = Double(max(layout.canvasWidth, layout.canvasHeight)) * 0.45

        for srcPt in perimeter {
            guard let canvasPt = PanoramaProjectionSolver.forwardProjectToCanvas(
                sx: srcPt.x, sy: srcPt.y, frame: frame, layout: layout
            ) else {
                started = false
                prevCanvasPt = nil
                continue
            }
            let mapPt = projectToMap(canvasPt)
            if let prev = prevCanvasPt, simd_length(canvasPt - prev) > maxJump {
                // Guard against cylindrical/spherical +/-pi branch-cut jumps on near-360° sweeps.
                path.move(to: mapPt)
            } else if !started {
                path.move(to: mapPt)
                started = true
            } else {
                path.addLine(to: mapPt)
            }
            prevCanvasPt = canvasPt
        }
        if started {
            path.closeSubpath()
        }
        return path
    }
}
