import CoreGraphics
import Foundation
import simd
import KestrelCore

/// Resolves automatic vs. explicit panorama projections (`.planar`, `.cylindrical`, `.spherical`),
/// computes horizon-leveled canvas layouts, and provides exact forward/inverse coordinate maps
/// matching `PanoramaShaders.swift` 1:1.
internal enum PanoramaProjectionSolver {
    /// Maximum safe output canvas width supported by tiled rendering.
    static let maxSafeCanvasWidth: Int = 32_768
    /// Maximum safe output canvas height supported by tiled rendering.
    static let maxSafeCanvasHeight: Int = 16_384

    /// Builds a complete `PanoramaCanvasLayout` from registration output, EXIF focal lengths,
    /// requested projection, horizon angle, and optional `maxWorkingDimension` cap.
    ///
    /// Args:
    ///   request: Original `PanoramaRequest` specifying projection mode, horizon angle, and size cap.
    ///   decodedImages: Decoded `CGImage` frames corresponding 1:1 with `request.assets`.
    ///   registration: Global registration result from `PanoramaRegistrationEngine`.
    ///   linearProxies: Downscaled linear RGBA proxies used for optional cylindrical/spherical offset polish.
    ///
    /// Returns:
    ///   A resolved `PanoramaCanvasLayout` ready for gain compensation, seam finding, and blending.
    ///
    /// Throws:
    ///   `PanoramaError.invalidCanvasBounds` if computed output bounds are degenerate.
    static func buildLayout(
        request: PanoramaRequest,
        decodedImages: [CGImage],
        registration: GlobalRegistrationResult,
        linearProxies: [PanoramaLinearImage]
    ) throws -> PanoramaCanvasLayout {
        let count = decodedImages.count
        let anchorIndex = registration.anchorIndex
        let refW = Double(decodedImages[anchorIndex].width)
        let refH = Double(decodedImages[anchorIndex].height)

        // 1. Estimate focal length in full-res pixels from EXIF `focalLengthMM` (35mm equivalent baseline).
        let focalMM = estimateFocalLengthMM(assets: request.assets)
        let sensorWidthMM = 36.0
        let singleFrameFOVXRad = 2.0 * atan(sensorWidthMM / (2.0 * focalMM))
        let singleFrameFOVXDeg = singleFrameFOVXRad * 180.0 / .pi
        let baseFocalLengthPx = (refW * 0.5) / tan(singleFrameFOVXRad * 0.5)

        // 2. Estimate total horizontal and vertical sweep FOV from registered centers + frame size.
        let xs = registration.globalCenters.map(\.x)
        let ys = registration.globalCenters.map(\.y)
        let totalSpanX = ((xs.max() ?? 0) - (xs.min() ?? 0)) + refW
        let totalSpanY = ((ys.max() ?? 0) - (ys.min() ?? 0)) + refH

        let estimatedFOVXDeg = singleFrameFOVXDeg * (totalSpanX / max(refW, 1.0))
        let singleFrameFOVYDeg = 2.0 * atan((refH * 0.5) / max(baseFocalLengthPx, 1.0)) * 180.0 / .pi
        let estimatedFOVYDeg = singleFrameFOVYDeg * (totalSpanY / max(refH, 1.0))

        // 3. Resolve `.auto` projection:
        //    - `.planar` for narrow sweeps (`< 55°` estimated horizontal FOV)
        //    - `.spherical` for genuine multi-row 2D sweeps or extreme vertical coverage
        //    - `.cylindrical` for wider single-row horizontal sweeps (`>= 55°`)
        let verticalSpanFrames = totalSpanY / max(refH, 1.0)
        let resolvedProjection: PanoramaProjection
        switch request.projection {
        case .auto:
            if estimatedFOVXDeg < 55.0 && !registration.isMultiRowGrid {
                resolvedProjection = .planar
            } else if registration.isMultiRowGrid || (verticalSpanFrames > 1.45 && estimatedFOVYDeg > 70.0) {
                resolvedProjection = .spherical
            } else {
                resolvedProjection = .cylindrical
            }
        case .planar, .cylindrical, .spherical:
            resolvedProjection = request.projection
        }

        // 4. Compute projected offsets for cylindrical/spherical sweeps and refine pairwise alignment on the curve.
        var projOffsets = [SIMD2<Double>](repeating: .zero, count: count)
        var localRolls = registration.localRollsRadians

        if resolvedProjection == .cylindrical || resolvedProjection == .spherical {
            // Convert consecutive full-res translations to cylindrical/spherical arc displacements.
            var consecutiveOffsets = [SIMD2<Double>](repeating: .zero, count: count)
            for i in 0..<(count - 1) {
                let edge = registration.pairwiseEdges[i]
                let step = projectedArcStep(
                    delta: edge.translation,
                    focalLength: baseFocalLengthPx,
                    projection: resolvedProjection
                )
                consecutiveOffsets[i + 1] = consecutiveOffsets[i] + step
            }

            // Optionally refine adjacent projected offsets using warped linear proxies for subpixel seam lock.
            if linearProxies.count == count, linearProxies[anchorIndex].width > 0 {
                let proxyScale = Double(linearProxies[anchorIndex].width) / max(refW, 1.0)
                let proxyFocal = baseFocalLengthPx * proxyScale
                var warpedProxies: [PanoramaLinearImage] = []
                warpedProxies.reserveCapacity(count)
                for i in 0..<count {
                    warpedProxies.append(
                        warpProxyToCurve(
                            linearProxies[i],
                            focalLength: proxyFocal,
                            roll: localRolls[i],
                            projection: resolvedProjection
                        )
                    )
                }

                var refinedOffsets = [SIMD2<Double>](repeating: .zero, count: count)
                for i in 0..<(count - 1) {
                    let initialStepProxy = (consecutiveOffsets[i + 1] - consecutiveOffsets[i]) * proxyScale
                    let refined = PanoramaRegistrationEngine.refineProjectedTranslation(
                        fromProxy: warpedProxies[i + 1],
                        toProxy: warpedProxies[i],
                        initialOffset: initialStepProxy
                    )
                    if refined.ncc > 0.35 {
                        refinedOffsets[i + 1] = refinedOffsets[i] + (refined.offset / proxyScale)
                    } else {
                        refinedOffsets[i + 1] = refinedOffsets[i] + (consecutiveOffsets[i + 1] - consecutiveOffsets[i])
                    }
                }
                consecutiveOffsets = refinedOffsets
            }

            let anchorPos = consecutiveOffsets[anchorIndex]
            for i in 0..<count {
                projOffsets[i] = consecutiveOffsets[i] - anchorPos
                // Clamp residual roll tightly in curved projections so straight horizons don't twist.
                localRolls[i] = max(-0.12, min(0.12, localRolls[i]))
            }
        }

        // 5. Combined horizon angle: automatic drift leveling + explicit user `request.horizonAngleDegrees`.
        let userHorizonRad = request.horizonAngleDegrees * .pi / 180.0
        let totalHorizonRad = registration.autoLevelRadians + userHorizonRad

        // 6. Compute unrotated bounding box at unit scale (`frameScale = 1.0`) across all frames.
        let initialFrames: [PanoramaFrameGeometry] = (0..<count).map { i in
            let w = decodedImages[i].width
            let h = decodedImages[i].height
            let fwdH = registration.homographiesToAnchor[i]
            let invH = PanoramaRegistrationEngine.invertHomography(fwdH) ?? matrix_identity_double3x3
            return PanoramaFrameGeometry(
                index: i,
                sourceWidth: w,
                sourceHeight: h,
                forwardHomography: fwdH,
                inverseHomography: invH,
                projectedOffsetX: projOffsets[i].x,
                projectedOffsetY: projOffsets[i].y,
                localRollRadians: localRolls[i],
                frameScale: 1.0,
                linearGain: SIMD3<Float>(1, 1, 1),
                canvasBounds: .zero
            )
        }

        let unrotatedRect = computeUnrotatedBounds(
            frames: initialFrames,
            projection: resolvedProjection,
            focalLength: baseFocalLengthPx
        )
        guard unrotatedRect.width > 16, unrotatedRect.height > 16,
              unrotatedRect.width.isFinite, unrotatedRect.height.isFinite else {
            throw PanoramaError.invalidCanvasBounds(
                width: Int(unrotatedRect.width),
                height: Int(unrotatedRect.height)
            )
        }

        let unrotCX = unrotatedRect.midX
        let unrotCY = unrotatedRect.midY

        // 7. Compute rotated bounding box after applying horizon leveling rotation.
        let rawRotatedSize = computeRotatedBoundsSize(
            frames: initialFrames,
            projection: resolvedProjection,
            focalLength: baseFocalLengthPx,
            unrotatedCenterX: unrotCX,
            unrotatedCenterY: unrotCY,
            horizonRadians: totalHorizonRad
        )

        // 8. Determine global canvas scale factor honoring `maxWorkingDimension` and safe tile limits.
        var canvasScale = 1.0
        if let maxDim = request.maxWorkingDimension, maxDim > 0 {
            let longest = max(rawRotatedSize.width, rawRotatedSize.height)
            if longest > Double(maxDim) {
                canvasScale = min(canvasScale, Double(maxDim) / longest)
            }
        }
        if rawRotatedSize.width * canvasScale > Double(maxSafeCanvasWidth) {
            canvasScale = min(canvasScale, Double(maxSafeCanvasWidth) / rawRotatedSize.width)
        }
        if rawRotatedSize.height * canvasScale > Double(maxSafeCanvasHeight) {
            canvasScale = min(canvasScale, Double(maxSafeCanvasHeight) / rawRotatedSize.height)
        }

        let finalWidth = max(16, Int((rawRotatedSize.width * canvasScale).rounded(.up)))
        let finalHeight = max(16, Int((rawRotatedSize.height * canvasScale).rounded(.up)))
        let scaledFocal = max(16.0, baseFocalLengthPx * canvasScale)
        let scaledUnrotCX = unrotCX * canvasScale
        let scaledUnrotCY = unrotCY * canvasScale
        let canvasCX = Double(finalWidth) * 0.5
        let canvasCY = Double(finalHeight) * 0.5

        // Scale planar homographies and cylindrical/spherical offsets into final canvas pixel units.
        let scaleM = simd_double3x3(
            SIMD3<Double>(canvasScale, 0, 0),
            SIMD3<Double>(0, canvasScale, 0),
            SIMD3<Double>(0, 0, 1)
        )

        var finalFrames: [PanoramaFrameGeometry] = []
        finalFrames.reserveCapacity(count)

        for i in 0..<count {
            let f = initialFrames[i]
            let scaledFwdH = scaleM * f.forwardHomography
            let scaledInvH = PanoramaRegistrationEngine.invertHomography(scaledFwdH) ?? matrix_identity_double3x3
            var geom = PanoramaFrameGeometry(
                index: i,
                sourceWidth: f.sourceWidth,
                sourceHeight: f.sourceHeight,
                forwardHomography: scaledFwdH,
                inverseHomography: scaledInvH,
                projectedOffsetX: f.projectedOffsetX * canvasScale,
                projectedOffsetY: f.projectedOffsetY * canvasScale,
                localRollRadians: f.localRollRadians,
                frameScale: canvasScale,
                linearGain: SIMD3<Float>(1, 1, 1),
                canvasBounds: .zero
            )
            geom.canvasBounds = frameCanvasBounds(
                frame: geom,
                projection: resolvedProjection,
                focalLength: scaledFocal,
                canvasCenterX: canvasCX,
                canvasCenterY: canvasCY,
                unrotatedCenterX: scaledUnrotCX,
                unrotatedCenterY: scaledUnrotCY,
                horizonRadians: totalHorizonRad,
                canvasWidth: finalWidth,
                canvasHeight: finalHeight
            )
            finalFrames.append(geom)
        }

        return PanoramaCanvasLayout(
            resolvedProjection: resolvedProjection,
            canvasWidth: finalWidth,
            canvasHeight: finalHeight,
            focalLengthPixels: scaledFocal,
            horizonRadians: totalHorizonRad,
            canvasCenterX: canvasCX,
            canvasCenterY: canvasCY,
            unrotatedCenterX: scaledUnrotCX,
            unrotatedCenterY: scaledUnrotCY,
            estimatedHorizontalFOVDegrees: estimatedFOVXDeg,
            estimatedVerticalFOVDegrees: estimatedFOVYDeg,
            frames: finalFrames
        )
    }

    // MARK: - Exact Forward & Inverse Projection Math (Mirrors PanoramaShaders.swift)

    /// Maps a source frame pixel `(sx, sy)` into unrotated projected canvas coordinates `(u, v)`.
    ///
    /// Args:
    ///   sx: Source X pixel coordinate.
    ///   sy: Source Y pixel coordinate.
    ///   frame: Frame geometry descriptor.
    ///   projection: Resolved projection mode.
    ///   focalLength: Working focal length in pixels.
    ///
    /// Returns:
    ///   Unrotated projected coordinate `(u, v)`, or `nil` if behind the camera plane.
    @inline(__always)
    static func forwardProjectUnrotated(
        sx: Double,
        sy: Double,
        frame: PanoramaFrameGeometry,
        projection: PanoramaProjection,
        focalLength: Double
    ) -> SIMD2<Double>? {
        switch projection {
        case .planar, .auto:
            let p = frame.forwardHomography * SIMD3<Double>(sx, sy, 1.0)
            guard p.z > 1e-5 else { return nil }
            return SIMD2<Double>(p.x / p.z, p.y / p.z)

        case .cylindrical:
            let px = (sx - Double(frame.sourceWidth) * 0.5) * frame.frameScale
            let py = (sy - Double(frame.sourceHeight) * 0.5) * frame.frameScale
            let theta = atan2(px, focalLength)
            let rx = focalLength * theta
            let ry = py * cos(theta)
            let cosR = cos(frame.localRollRadians)
            let sinR = sin(frame.localRollRadians)
            let du = rx * cosR - ry * sinR
            let dv = rx * sinR + ry * cosR
            return SIMD2<Double>(du + frame.projectedOffsetX, dv + frame.projectedOffsetY)

        case .spherical:
            let px = (sx - Double(frame.sourceWidth) * 0.5) * frame.frameScale
            let py = (sy - Double(frame.sourceHeight) * 0.5) * frame.frameScale
            let theta = atan2(px, focalLength)
            let phi = atan2(py, hypot(px, focalLength))
            let rx = focalLength * theta
            let ry = focalLength * phi
            let cosR = cos(frame.localRollRadians)
            let sinR = sin(frame.localRollRadians)
            let du = rx * cosR - ry * sinR
            let dv = rx * sinR + ry * cosR
            return SIMD2<Double>(du + frame.projectedOffsetX, dv + frame.projectedOffsetY)
        }
    }

    /// Maps an output canvas pixel `(canvasX, canvasY)` back to continuous source frame pixel `(sx, sy)`.
    ///
    /// Note: Matches `panoWarpFrame` in `PanoramaShaders.swift` identically.
    ///
    /// Args:
    ///   canvasX: Continuous horizontal output canvas coordinate.
    ///   canvasY: Continuous vertical output canvas coordinate.
    ///   frame: Target source frame geometry.
    ///   layout: Active panorama canvas layout.
    ///
    /// Returns:
    ///   Continuous source pixel `(sx, sy)` when inside the valid source frame bounds; otherwise `nil`.
    @inline(__always)
    static func inverseProjectToSource(
        canvasX: Double,
        canvasY: Double,
        frame: PanoramaFrameGeometry,
        layout: PanoramaCanvasLayout
    ) -> SIMD2<Double>? {
        let dx = canvasX - layout.canvasCenterX
        let dy = canvasY - layout.canvasCenterY
        let cosH = cos(layout.horizonRadians)
        let sinH = sin(layout.horizonRadians)
        let ux = dx * cosH + dy * sinH + layout.unrotatedCenterX
        let vy = -dx * sinH + dy * cosH + layout.unrotatedCenterY

        let sx: Double
        let sy: Double

        switch layout.resolvedProjection {
        case .planar, .auto:
            let p = frame.inverseHomography * SIMD3<Double>(ux, vy, 1.0)
            guard p.z > 1e-5 else { return nil }
            sx = p.x / p.z
            sy = p.y / p.z

        case .cylindrical:
            let du = ux - frame.projectedOffsetX
            let dv = vy - frame.projectedOffsetY
            let cosR = cos(frame.localRollRadians)
            let sinR = sin(frame.localRollRadians)
            let rx = du * cosR + dv * sinR
            let ry = -du * sinR + dv * cosR
            let theta = rx / max(layout.focalLengthPixels, 1.0)
            guard abs(theta) < 1.36 else { return nil }
            let cosT = cos(theta)
            guard cosT > 0.15 else { return nil }
            let px = layout.focalLengthPixels * tan(theta)
            let py = ry / cosT
            sx = px / max(frame.frameScale, 1e-5) + Double(frame.sourceWidth) * 0.5
            sy = py / max(frame.frameScale, 1e-5) + Double(frame.sourceHeight) * 0.5

        case .spherical:
            let du = ux - frame.projectedOffsetX
            let dv = vy - frame.projectedOffsetY
            let cosR = cos(frame.localRollRadians)
            let sinR = sin(frame.localRollRadians)
            let rx = du * cosR + dv * sinR
            let ry = -du * sinR + dv * cosR
            let theta = rx / max(layout.focalLengthPixels, 1.0)
            let phi = ry / max(layout.focalLengthPixels, 1.0)
            guard abs(theta) < 1.36, abs(phi) < 1.36 else { return nil }
            let cosPhi = cos(phi)
            let sinPhi = sin(phi)
            let cosTheta = cos(theta)
            let sinTheta = sin(theta)
            let rayX = cosPhi * sinTheta
            let rayY = sinPhi
            let rayZ = cosPhi * cosTheta
            guard rayZ > 0.15 else { return nil }
            let px = layout.focalLengthPixels * (rayX / rayZ)
            let py = layout.focalLengthPixels * (rayY / rayZ)
            sx = px / max(frame.frameScale, 1e-5) + Double(frame.sourceWidth) * 0.5
            sy = py / max(frame.frameScale, 1e-5) + Double(frame.sourceHeight) * 0.5
        }

        guard sx >= 0.5, sy >= 0.5,
              sx <= Double(frame.sourceWidth) - 0.5,
              sy <= Double(frame.sourceHeight) - 0.5 else {
            return nil
        }
        return SIMD2<Double>(sx, sy)
    }

    // MARK: - Private Geometry Helpers

    private static func estimateFocalLengthMM(assets: [PhotoAsset]) -> Double {
        let valid = assets.compactMap(\.metadata.focalLengthMM).filter { $0 >= 8.0 && $0 <= 1200.0 }.sorted()
        guard !valid.isEmpty else {
            return 35.0 // Standard default when EXIF focal length is absent.
        }
        return valid[valid.count / 2]
    }

    private static func projectedArcStep(
        delta: SIMD2<Double>,
        focalLength: Double,
        projection: PanoramaProjection
    ) -> SIMD2<Double> {
        let theta = atan2(delta.x, focalLength)
        let du = focalLength * theta
        let dv: Double
        if projection == .spherical {
            let phi = atan2(delta.y, hypot(delta.x, focalLength))
            dv = focalLength * phi
        } else {
            dv = delta.y * cos(theta)
        }
        return SIMD2<Double>(du, dv)
    }

    private static func warpProxyToCurve(
        _ proxy: PanoramaLinearImage,
        focalLength: Double,
        roll: Double,
        projection: PanoramaProjection
    ) -> PanoramaLinearImage {
        var out = PanoramaLinearImage(width: proxy.width, height: proxy.height)
        let cx = Double(proxy.width) * 0.5
        let cy = Double(proxy.height) * 0.5
        let cosR = cos(roll)
        let sinR = sin(roll)
        let f = max(16.0, focalLength)

        for y in 0..<proxy.height {
            let dv = Double(y) + 0.5 - cy
            for x in 0..<proxy.width {
                let du = Double(x) + 0.5 - cx
                let rx = du * cosR + dv * sinR
                let ry = -du * sinR + dv * cosR
                let theta = rx / f
                guard abs(theta) < 1.35 else { continue }
                let sx: Double
                let sy: Double
                if projection == .cylindrical {
                    let cosT = cos(theta)
                    guard cosT > 0.15 else { continue }
                    sx = f * tan(theta) + cx
                    sy = ry / cosT + cy
                } else {
                    let phi = ry / f
                    guard abs(phi) < 1.35 else { continue }
                    let rayZ = cos(phi) * cos(theta)
                    guard rayZ > 0.15 else { continue }
                    sx = f * (cos(phi) * sin(theta) / rayZ) + cx
                    sy = f * (sin(phi) / rayZ) + cy
                }
                if sx >= 0, sy >= 0, sx <= Double(proxy.width - 1), sy <= Double(proxy.height - 1) {
                    let sample = proxy.sampleBilinear(x: sx, y: sy)
                    let base = (y * out.width + x) * 4
                    out.pixels[base + 0] = sample.x
                    out.pixels[base + 1] = sample.y
                    out.pixels[base + 2] = sample.z
                    out.pixels[base + 3] = 1.0
                }
            }
        }
        return out
    }

    private static func boundarySamples(width: Int, height: Int, steps: Int = 24) -> [SIMD2<Double>] {
        let w = Double(width)
        let h = Double(height)
        var pts: [SIMD2<Double>] = []
        pts.reserveCapacity(steps * 4)
        for i in 0...steps {
            let t = Double(i) / Double(steps)
            pts.append(SIMD2<Double>(w * t, 0))
            pts.append(SIMD2<Double>(w * t, h))
            pts.append(SIMD2<Double>(0, h * t))
            pts.append(SIMD2<Double>(w, h * t))
        }
        return pts
    }

    private static func computeUnrotatedBounds(
        frames: [PanoramaFrameGeometry],
        projection: PanoramaProjection,
        focalLength: Double
    ) -> CGRect {
        var minX = Double.greatestFiniteMagnitude
        var minY = Double.greatestFiniteMagnitude
        var maxX = -Double.greatestFiniteMagnitude
        var maxY = -Double.greatestFiniteMagnitude

        for frame in frames {
            for pt in boundarySamples(width: frame.sourceWidth, height: frame.sourceHeight) {
                guard let u = forwardProjectUnrotated(
                    sx: pt.x, sy: pt.y, frame: frame, projection: projection, focalLength: focalLength
                ) else { continue }
                minX = min(minX, u.x)
                minY = min(minY, u.y)
                maxX = max(maxX, u.x)
                maxY = max(maxY, u.y)
            }
        }
        guard minX < maxX, minY < maxY else { return .zero }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    private static func computeRotatedBoundsSize(
        frames: [PanoramaFrameGeometry],
        projection: PanoramaProjection,
        focalLength: Double,
        unrotatedCenterX: Double,
        unrotatedCenterY: Double,
        horizonRadians: Double
    ) -> CGSize {
        let cosH = cos(horizonRadians)
        let sinH = sin(horizonRadians)
        var maxAbsX = 0.0
        var maxAbsY = 0.0

        for frame in frames {
            for pt in boundarySamples(width: frame.sourceWidth, height: frame.sourceHeight) {
                guard let u = forwardProjectUnrotated(
                    sx: pt.x, sy: pt.y, frame: frame, projection: projection, focalLength: focalLength
                ) else { continue }
                let dx = u.x - unrotatedCenterX
                let dy = u.y - unrotatedCenterY
                let rx = dx * cosH - dy * sinH
                let ry = dx * sinH + dy * cosH
                maxAbsX = max(maxAbsX, abs(rx))
                maxAbsY = max(maxAbsY, abs(ry))
            }
        }
        return CGSize(width: maxAbsX * 2.0, height: maxAbsY * 2.0)
    }

    private static func frameCanvasBounds(
        frame: PanoramaFrameGeometry,
        projection: PanoramaProjection,
        focalLength: Double,
        canvasCenterX: Double,
        canvasCenterY: Double,
        unrotatedCenterX: Double,
        unrotatedCenterY: Double,
        horizonRadians: Double,
        canvasWidth: Int,
        canvasHeight: Int
    ) -> CGRect {
        let cosH = cos(horizonRadians)
        let sinH = sin(horizonRadians)
        var minX = Double.greatestFiniteMagnitude
        var minY = Double.greatestFiniteMagnitude
        var maxX = -Double.greatestFiniteMagnitude
        var maxY = -Double.greatestFiniteMagnitude

        for pt in boundarySamples(width: frame.sourceWidth, height: frame.sourceHeight, steps: 20) {
            guard let u = forwardProjectUnrotated(
                sx: pt.x, sy: pt.y, frame: frame, projection: projection, focalLength: focalLength
            ) else { continue }
            let dx = u.x - unrotatedCenterX
            let dy = u.y - unrotatedCenterY
            let cx = (dx * cosH - dy * sinH) + canvasCenterX
            let cy = (dx * sinH + dy * cosH) + canvasCenterY
            minX = min(minX, cx)
            minY = min(minY, cy)
            maxX = max(maxX, cx)
            maxY = max(maxY, cy)
        }
        guard minX < maxX, minY < maxY else { return .zero }
        let clampedMinX = max(0.0, floor(minX) - 2.0)
        let clampedMinY = max(0.0, floor(minY) - 2.0)
        let clampedMaxX = min(Double(canvasWidth), ceil(maxX) + 2.0)
        let clampedMaxY = min(Double(canvasHeight), ceil(maxY) + 2.0)
        return CGRect(
            x: clampedMinX,
            y: clampedMinY,
            width: max(0.0, clampedMaxX - clampedMinX),
            height: max(0.0, clampedMaxY - clampedMinY)
        )
    }
}
