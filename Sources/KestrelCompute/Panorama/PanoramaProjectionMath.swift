import CoreGraphics
import Foundation
import simd
import KestrelCore

/// Resolves automatic vs. explicit panorama projections (`.planar`, `.cylindrical`, `.spherical`),
/// performs 3D spherical rotation bundle adjustment (`R_i ∈ SO(3), f`) with Brown & Lowe (2007) §5
/// horizon wave straightening, and provides exact forward/inverse coordinate maps matching
/// `PanoramaShaders.swift` 1:1.
internal enum PanoramaProjectionSolver {
    /// Maximum safe output canvas width supported by tiled rendering (`65,536 px` allows full-sensor 12+ frame 40 MP sweeps).
    static let maxSafeCanvasWidth: Int = 65_536
    /// Maximum safe output canvas height supported by tiled rendering.
    static let maxSafeCanvasHeight: Int = 16_384
    /// Maximum safe pre-crop canvas pixel budget (`220 MP` = `1.76 GB` 16-bit RGBA, preserving 100% native `5,152 px` 40 MP height on 12-frame sweeps).
    static let maxSafeCanvasPixels: Int = 220_000_000

    /// Builds a complete `PanoramaCanvasLayout` from registration output, EXIF focal lengths,
    /// 3D spherical rotation bundle adjustment, horizon wave straightening, and size caps.
    ///
    /// Args:
    ///   request: Original `PanoramaRequest` specifying projection mode, horizon angle, and size cap.
    ///   decodedImages: Decoded `CGImage` frames corresponding 1:1 with `request.assets`.
    ///   registration: Global registration result from `PanoramaRegistrationEngine`.
    ///   linearProxies: Downscaled linear RGBA proxies matching `decodedImages`.
    ///   upscaleFromProxy: Optional canvas scale multiplier when upscaling directly from proxy images.
    ///   capCanvasToMaxWorkingDimension: When `true` and `upscaleFromProxy <= 1.001`, clamps the
    ///     longest canvas side to `request.maxWorkingDimension` (used for small single-pass runs).
    ///
    /// Returns:
    ///   A resolved `PanoramaCanvasLayout` ready for vignette/gain compensation, seam finding, and blending.
    ///
    /// Throws:
    ///   `PanoramaError.invalidCanvasBounds` if computed output bounds are degenerate.
    static func buildLayout(
        request: PanoramaRequest,
        decodedImages: [CGImage],
        registration: GlobalRegistrationResult,
        linearProxies: [PanoramaLinearImage],
        upscaleFromProxy: Double = 1.0,
        capCanvasToMaxWorkingDimension: Bool = true
    ) throws -> PanoramaCanvasLayout {
        _ = linearProxies
        let count = decodedImages.count
        let anchorIndex = registration.anchorIndex
        let refW = Double(decodedImages[anchorIndex].width)
        let refH = Double(decodedImages[anchorIndex].height)
        let refLongestPx = max(refW, refH)

        // 1. Resolve 35mm-equivalent focal length (auto-inferring APS-C/MFT/GFX crop factors)
        //    and map 36.0 mm full-frame width to the LONGEST sensor dimension `max(refW, refH)`
        //    so portrait-oriented sweeps use 24 mm horizontal width instead of 36 mm.
        let (focalMM, hasEXIFFocal) = estimateFocalLength35mm(assets: request.assets)
        let sensorLongestMM = 36.0
        let fov35mmLongestRad = 2.0 * atan(sensorLongestMM / (2.0 * focalMM))
        let exifFocalLengthPx = (refLongestPx * 0.5) / tan(fov35mmLongestRad * 0.5)

        let singleFrameFOVXDeg = 2.0 * atan((refW * 0.5) / max(exifFocalLengthPx, 1.0)) * 180.0 / .pi
        let singleFrameFOVYDeg = 2.0 * atan((refH * 0.5) / max(exifFocalLengthPx, 1.0)) * 180.0 / .pi

        // 2. Estimate total horizontal and vertical sweep FOV from registered centers + frame size.
        let xs = registration.globalCenters.map(\.x)
        let ys = registration.globalCenters.map(\.y)
        let totalSpanX = ((xs.max() ?? 0) - (xs.min() ?? 0)) + refW
        let totalSpanY = ((ys.max() ?? 0) - (ys.min() ?? 0)) + refH

        var estimatedFOVXDeg = singleFrameFOVXDeg * (totalSpanX / max(refW, 1.0))
        var estimatedFOVYDeg = singleFrameFOVYDeg * (totalSpanY / max(refH, 1.0))

        // 3. Solve 3D spherical camera rotations `R_i ∈ SO(3)` and refined focal length `f` via
        //    Huber-weighted Levenberg-Marquardt over ALL pairwise + cross-row matched feature rays,
        //    then apply Brown & Lowe (2007) §5 covariance-based horizon wave straightening.
        let frameSizes: [(width: Double, height: Double)] = decodedImages.map {
            (Double($0.width), Double($0.height))
        }
        let bundle = solve3DRotationBundle(
            frameSizes: frameSizes,
            anchorIndex: anchorIndex,
            edges: registration.pairwiseEdges,
            initialFocalPx: exifFocalLengthPx,
            hasEXIFFocal: hasEXIFFocal
        )
        let refinedFocalPx = bundle.focalLengthPixels
        let straightenedRotations = straightenHorizonWave(
            rotations: bundle.rotations,
            isMultiRowGrid: registration.isMultiRowGrid
        )

        // Recompute FOV estimate using bundle-refined focal length when well-conditioned.
        let refinedSingleFOVXDeg = 2.0 * atan((refW * 0.5) / max(refinedFocalPx, 1.0)) * 180.0 / .pi
        let refinedSingleFOVYDeg = 2.0 * atan((refH * 0.5) / max(refinedFocalPx, 1.0)) * 180.0 / .pi
        estimatedFOVXDeg = refinedSingleFOVXDeg * (totalSpanX / max(refW, 1.0))
        estimatedFOVYDeg = refinedSingleFOVYDeg * (totalSpanY / max(refH, 1.0))

        // 4. Resolve `.auto` projection:
        //    - `.planar` ONLY for short 2–3 frame narrow architectural/document stitches (`< 45°` horizontal FOV);
        //      never chain 8-DOF planar homographies across `>= 4` frames (even on long telephoto lenses) to
        //      prevent multi-hop projective keystone and vertical bow accumulation.
        //    - `.spherical` for genuine multi-row 2D sweeps or extreme vertical coverage.
        //    - `.cylindrical` for all `>= 4`-frame single-row sweeps and wider horizontal sweeps.
        let verticalSpanFrames = totalSpanY / max(refH, 1.0)
        let resolvedProjection: PanoramaProjection
        switch request.projection {
        case .auto:
            if count <= 3 && estimatedFOVXDeg < 45.0 && !registration.isMultiRowGrid {
                resolvedProjection = .planar
            } else if registration.isMultiRowGrid || (verticalSpanFrames > 1.45 && estimatedFOVYDeg > 70.0) {
                resolvedProjection = .spherical
            } else {
                resolvedProjection = .cylindrical
            }
        case .planar, .cylindrical, .spherical:
            resolvedProjection = request.projection
        }

        // 5. Combined post-projection horizon rotation angle:
        //    - Cylindrical & spherical already have 3D wave straightening baked into `R_i`, so only user tilt applies.
        //    - Planar applies automatic horizontal drift leveling + user tilt.
        let userHorizonRad = request.horizonAngleDegrees * .pi / 180.0
        let totalHorizonRad: Double = (resolvedProjection == .planar)
            ? (registration.autoLevelRadians + userHorizonRad)
            : userHorizonRad

        // 6. Compute unrotated bounding box at unit scale (`frameScale = 1.0`) across all frames.
        let initialFrames: [PanoramaFrameGeometry] = (0..<count).map { i in
            let w = decodedImages[i].width
            let h = decodedImages[i].height
            let fwdH = registration.homographiesToAnchor[i]
            let invH = PanoramaRegistrationEngine.invertHomography(fwdH) ?? matrix_identity_double3x3
            let fSource = refinedFocalPx * (Double(max(w, h)) / max(refLongestPx, 1.0))
            return PanoramaFrameGeometry(
                index: i,
                sourceWidth: w,
                sourceHeight: h,
                forwardHomography: fwdH,
                inverseHomography: invH,
                rotationMatrix: straightenedRotations[i],
                sourceFocalLengthPixels: fSource,
                frameScale: 1.0,
                linearGain: SIMD3<Float>(1, 1, 1),
                canvasBounds: .zero
            )
        }

        let unrotatedRect = computeUnrotatedBounds(
            frames: initialFrames,
            projection: resolvedProjection,
            focalLength: refinedFocalPx
        )
        guard unrotatedRect.width.isFinite, unrotatedRect.height.isFinite,
              unrotatedRect.origin.x.isFinite, unrotatedRect.origin.y.isFinite,
              unrotatedRect.width > 16, unrotatedRect.height > 16 else {
            throw PanoramaError.invalidCanvasBounds(
                width: safeInt(unrotatedRect.width),
                height: safeInt(unrotatedRect.height)
            )
        }

        let unrotCX = unrotatedRect.midX
        let unrotCY = unrotatedRect.midY
        guard unrotCX.isFinite, unrotCY.isFinite else {
            throw PanoramaError.invalidCanvasBounds(width: 0, height: 0)
        }

        // 7. Compute rotated bounding box after applying horizon rotation.
        let rawRotatedSize = computeRotatedBoundsSize(
            frames: initialFrames,
            projection: resolvedProjection,
            focalLength: refinedFocalPx,
            unrotatedCenterX: unrotCX,
            unrotatedCenterY: unrotCY,
            horizonRadians: totalHorizonRad
        )
        guard rawRotatedSize.width.isFinite, rawRotatedSize.height.isFinite,
              rawRotatedSize.width > 16, rawRotatedSize.height > 16 else {
            throw PanoramaError.invalidCanvasBounds(
                width: safeInt(rawRotatedSize.width),
                height: safeInt(rawRotatedSize.height)
            )
        }

        // 8. Determine global canvas scale factor honoring `upscaleFromProxy` (full native sensor resolution
        //    from 1024px alignment proxies), optional `maxWorkingDimension`, and safe tile/memory limits.
        var canvasScale = (upscaleFromProxy.isFinite && upscaleFromProxy > 0) ? max(1.0, upscaleFromProxy) : 1.0
        if capCanvasToMaxWorkingDimension,
           let maxDim = request.maxWorkingDimension,
           maxDim > 0,
           upscaleFromProxy <= 1.001 {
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
        let scaledWEstimate = rawRotatedSize.width * canvasScale
        let scaledHEstimate = rawRotatedSize.height * canvasScale
        let projectedPixels = scaledWEstimate * scaledHEstimate
        if !projectedPixels.isFinite || projectedPixels > Double(maxSafeCanvasPixels) {
            let safePixels = projectedPixels.isFinite ? projectedPixels : Double(maxSafeCanvasWidth) * Double(maxSafeCanvasHeight)
            canvasScale *= sqrt(Double(maxSafeCanvasPixels) / max(safePixels, 1.0))
        }

        let finalWidthD = (rawRotatedSize.width * canvasScale).rounded(.up)
        let finalHeightD = (rawRotatedSize.height * canvasScale).rounded(.up)
        guard canvasScale.isFinite, canvasScale > 0,
              finalWidthD.isFinite, finalHeightD.isFinite,
              finalWidthD >= 1, finalHeightD >= 1 else {
            throw PanoramaError.invalidCanvasBounds(
                width: safeInt(finalWidthD),
                height: safeInt(finalHeightD)
            )
        }

        let finalWidth = max(16, min(maxSafeCanvasWidth, Int(min(Double(maxSafeCanvasWidth), finalWidthD))))
        let finalHeight = max(16, min(maxSafeCanvasHeight, Int(min(Double(maxSafeCanvasHeight), finalHeightD))))
        let scaledFocal = max(16.0, refinedFocalPx * canvasScale)
        let scaledUnrotCX = unrotCX * canvasScale
        let scaledUnrotCY = unrotCY * canvasScale
        let canvasCX = Double(finalWidth) * 0.5
        let canvasCY = Double(finalHeight) * 0.5

        // Scale planar homographies into final canvas pixel units; 3D rotations remain unit-scale
        // while `scaledFocal` scales the cylinder/sphere projection radius cleanly.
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
                rotationMatrix: f.rotationMatrix,
                sourceFocalLengthPixels: f.sourceFocalLengthPixels,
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
            vignette: .identity,
            frames: finalFrames
        )
    }

    /// Deterministically scales an already-solved Pass-1 proxy `PanoramaCanvasLayout` to full native
    /// sensor canvas resolution while preserving the exact 3D rotations, horizon straightening,
    /// radial vignetting, and per-frame RGB gains with zero numerical drift.
    ///
    /// Clamps the effective canvas scale against `maxSafeCanvasWidth` (`65,536 px`),
    /// `maxSafeCanvasHeight` (`16,384 px`), and `maxSafeCanvasPixels` (`220 MP`). Frame source
    /// dimensions (`sourceWidth`, `sourceHeight`, `sourceFocalLengthPixels`) remain in Pass-1
    /// registration space so matched feature coordinates align 1:1 and `PanoramaTileBlender` maps
    /// arbitrary full-sensor frames cleanly via independent per-axis `(scaleX, scaleY)`.
    ///
    /// Args:
    ///   proxyLayout: Solved Pass-1 layout with `vignette` and `frames[i].linearGain` populated.
    ///   upscaleFactor: Target multiplicative scale from Pass-1 proxy resolution to native sensor resolution.
    ///
    /// Returns:
    ///   A deterministically upscaled `PanoramaCanvasLayout` ready for Stage 5 seam mapping and Stage 6 blending.
    static func upscaleLayout(
        _ proxyLayout: PanoramaCanvasLayout,
        upscaleFactor: Double
    ) -> PanoramaCanvasLayout {
        guard upscaleFactor.isFinite, upscaleFactor > 0 else {
            return proxyLayout
        }
        var scale = max(1.0, upscaleFactor)
        let baseW = Double(max(1, proxyLayout.canvasWidth))
        let baseH = Double(max(1, proxyLayout.canvasHeight))

        if baseW * scale > Double(maxSafeCanvasWidth) {
            scale = min(scale, Double(maxSafeCanvasWidth) / baseW)
        }
        if baseH * scale > Double(maxSafeCanvasHeight) {
            scale = min(scale, Double(maxSafeCanvasHeight) / baseH)
        }
        let projectedPixels = (baseW * scale) * (baseH * scale)
        if !projectedPixels.isFinite || projectedPixels > Double(maxSafeCanvasPixels) {
            let safePixels = projectedPixels.isFinite ? projectedPixels : Double(maxSafeCanvasWidth) * Double(maxSafeCanvasHeight)
            scale *= sqrt(Double(maxSafeCanvasPixels) / max(safePixels, 1.0))
        }

        guard scale.isFinite, scale > 1.0001 else {
            return proxyLayout
        }

        let newWidthD = (baseW * scale).rounded(.up)
        let newHeightD = (baseH * scale).rounded(.up)
        guard newWidthD.isFinite, newHeightD.isFinite else {
            return proxyLayout
        }
        let newWidth = max(16, min(maxSafeCanvasWidth, Int(min(Double(maxSafeCanvasWidth), newWidthD))))
        let newHeight = max(16, min(maxSafeCanvasHeight, Int(min(Double(maxSafeCanvasHeight), newHeightD))))
        let newFocal = max(16.0, proxyLayout.focalLengthPixels * scale)
        let newUnrotCX = proxyLayout.unrotatedCenterX * scale
        let newUnrotCY = proxyLayout.unrotatedCenterY * scale
        let newCanvasCX = Double(newWidth) * 0.5
        let newCanvasCY = Double(newHeight) * 0.5

        let scaleM = simd_double3x3(
            SIMD3<Double>(scale, 0, 0),
            SIMD3<Double>(0, scale, 0),
            SIMD3<Double>(0, 0, 1)
        )

        let scaledFrames: [PanoramaFrameGeometry] = proxyLayout.frames.map { frame in
            let scaledFwdH = scaleM * frame.forwardHomography
            let scaledInvH = PanoramaRegistrationEngine.invertHomography(scaledFwdH) ?? matrix_identity_double3x3
            var geom = PanoramaFrameGeometry(
                index: frame.index,
                sourceWidth: frame.sourceWidth,
                sourceHeight: frame.sourceHeight,
                forwardHomography: scaledFwdH,
                inverseHomography: scaledInvH,
                rotationMatrix: frame.rotationMatrix,
                sourceFocalLengthPixels: frame.sourceFocalLengthPixels,
                frameScale: frame.frameScale * scale,
                linearGain: frame.linearGain,
                canvasBounds: .zero
            )
            geom.canvasBounds = frameCanvasBounds(
                frame: geom,
                projection: proxyLayout.resolvedProjection,
                focalLength: newFocal,
                canvasCenterX: newCanvasCX,
                canvasCenterY: newCanvasCY,
                unrotatedCenterX: newUnrotCX,
                unrotatedCenterY: newUnrotCY,
                horizonRadians: proxyLayout.horizonRadians,
                canvasWidth: newWidth,
                canvasHeight: newHeight
            )
            return geom
        }

        return PanoramaCanvasLayout(
            resolvedProjection: proxyLayout.resolvedProjection,
            canvasWidth: newWidth,
            canvasHeight: newHeight,
            focalLengthPixels: newFocal,
            horizonRadians: proxyLayout.horizonRadians,
            canvasCenterX: newCanvasCX,
            canvasCenterY: newCanvasCY,
            unrotatedCenterX: newUnrotCX,
            unrotatedCenterY: newUnrotCY,
            estimatedHorizontalFOVDegrees: proxyLayout.estimatedHorizontalFOVDegrees,
            estimatedVerticalFOVDegrees: proxyLayout.estimatedVerticalFOVDegrees,
            vignette: proxyLayout.vignette,
            frames: scaledFrames
        )
    }

    // MARK: - Exact Forward & Inverse Projection Math (Mirrors PanoramaShaders.swift 1:1)

    /// Maps a source frame pixel `(sx, sy)` into unrotated projected canvas coordinates `(u, v)`.
    ///
    /// Args:
    ///   sx: Source X pixel coordinate.
    ///   sy: Source Y pixel coordinate.
    ///   frame: Frame geometry descriptor.
    ///   projection: Resolved projection mode.
    ///   focalLength: Working canvas focal length in pixels (cylinder/sphere radius).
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
            let camRay = SIMD3<Double>(
                sx - Double(frame.sourceWidth) * 0.5,
                sy - Double(frame.sourceHeight) * 0.5,
                frame.sourceFocalLengthPixels
            )
            let w = frame.rotationMatrix * camRay
            let xz = hypot(w.x, w.z)
            guard xz > 1e-6 else { return nil }
            let theta = atan2(w.x, w.z)
            let u = focalLength * theta
            let v = focalLength * (w.y / xz)
            return SIMD2<Double>(u, v)

        case .spherical:
            let camRay = SIMD3<Double>(
                sx - Double(frame.sourceWidth) * 0.5,
                sy - Double(frame.sourceHeight) * 0.5,
                frame.sourceFocalLengthPixels
            )
            let w = frame.rotationMatrix * camRay
            let xz = hypot(w.x, w.z)
            let rLen = hypot(xz, w.y)
            guard rLen > 1e-6 else { return nil }
            let theta = atan2(w.x, w.z)
            let phi = atan2(w.y, xz)
            return SIMD2<Double>(focalLength * theta, focalLength * phi)
        }
    }

    /// Maps a source frame pixel `(sx, sy)` all the way into final rotated output canvas coordinates.
    ///
    /// Args:
    ///   sx: Source X pixel coordinate.
    ///   sy: Source Y pixel coordinate.
    ///   frame: Frame geometry descriptor.
    ///   layout: Active panorama canvas layout.
    ///
    /// Returns:
    ///   Output canvas coordinates `(canvasX, canvasY)`, or `nil` if projection is degenerate.
    @inline(__always)
    static func forwardProjectToCanvas(
        sx: Double,
        sy: Double,
        frame: PanoramaFrameGeometry,
        layout: PanoramaCanvasLayout
    ) -> SIMD2<Double>? {
        guard let u = forwardProjectUnrotated(
            sx: sx,
            sy: sy,
            frame: frame,
            projection: layout.resolvedProjection,
            focalLength: layout.focalLengthPixels
        ) else {
            return nil
        }
        let cosH = cos(layout.horizonRadians)
        let sinH = sin(layout.horizonRadians)
        let dx = u.x - layout.unrotatedCenterX
        let dy = u.y - layout.unrotatedCenterY
        let cx = (dx * cosH - dy * sinH) + layout.canvasCenterX
        let cy = (dx * sinH + dy * cosH) + layout.canvasCenterY
        return SIMD2<Double>(cx, cy)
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
            let invF = 1.0 / max(layout.focalLengthPixels, 1.0)
            let theta = ux * invF
            let h = vy * invF
            guard abs(theta) <= .pi else { return nil }
            let worldRay = SIMD3<Double>(sin(theta), h, cos(theta))
            let camRay = frame.rotationMatrix.transpose * worldRay
            let camLen = simd_length(camRay)
            guard camLen > 1e-6, camRay.z > 0.15 * camLen else { return nil }
            let invZ = frame.sourceFocalLengthPixels / camRay.z
            sx = camRay.x * invZ + Double(frame.sourceWidth) * 0.5
            sy = camRay.y * invZ + Double(frame.sourceHeight) * 0.5

        case .spherical:
            let invF = 1.0 / max(layout.focalLengthPixels, 1.0)
            let theta = ux * invF
            let phi = vy * invF
            guard abs(theta) <= .pi, abs(phi) < (.pi * 0.495) else { return nil }
            let cosPhi = cos(phi)
            let worldRay = SIMD3<Double>(cosPhi * sin(theta), sin(phi), cosPhi * cos(theta))
            let camRay = frame.rotationMatrix.transpose * worldRay
            guard camRay.z > 0.15 else { return nil }
            let invZ = frame.sourceFocalLengthPixels / camRay.z
            sx = camRay.x * invZ + Double(frame.sourceWidth) * 0.5
            sy = camRay.y * invZ + Double(frame.sourceHeight) * 0.5
        }

        guard sx >= 0.5, sy >= 0.5,
              sx <= Double(frame.sourceWidth) - 0.5,
              sy <= Double(frame.sourceHeight) - 0.5 else {
            return nil
        }
        return SIMD2<Double>(sx, sy)
    }

    // MARK: - 3D Spherical Rotation Bundle Adjustment (R_i ∈ SO(3), f)

    private struct BundleResidualSample {
        let fromIndex: Int
        let toIndex: Int
        let fromPt: SIMD2<Double>
        let toPt: SIMD2<Double>
        let weight: Double
    }

    /// Solves per-frame 3D camera rotations `R_i ∈ SO(3)` and refined focal length `f` via
    /// Maximum Spanning Tree initialization followed by Huber-weighted Levenberg-Marquardt
    /// over all pairwise + cross-row matched RANSAC feature rays.
    private static func solve3DRotationBundle(
        frameSizes: [(width: Double, height: Double)],
        anchorIndex: Int,
        edges: [PairwiseRegistration],
        initialFocalPx: Double,
        hasEXIFFocal: Bool
    ) -> (rotations: [simd_double3x3], focalLengthPixels: Double) {
        let n = frameSizes.count
        let refLongest = max(frameSizes[anchorIndex].width, frameSizes[anchorIndex].height)
        let fMin = hasEXIFFocal ? max(refLongest * 0.30, initialFocalPx * 0.65) : max(refLongest * 0.35, 64.0)
        let fMax = hasEXIFFocal ? min(refLongest * 24.0, initialFocalPx * 1.55) : max(refLongest * 14.0, initialFocalPx * 2.5)
        var focal = max(fMin, min(fMax, initialFocalPx))

        @inline(__always)
        func frameFocal(_ i: Int, _ baseF: Double) -> Double {
            let longest = max(frameSizes[i].width, frameSizes[i].height)
            return baseF * (longest / max(refLongest, 1.0))
        }

        @inline(__always)
        func intrinsicK(_ i: Int, _ baseF: Double) -> simd_double3x3 {
            let fi = frameFocal(i, baseF)
            let cx = frameSizes[i].width * 0.5
            let cy = frameSizes[i].height * 0.5
            return simd_double3x3(
                SIMD3<Double>(fi, 0, 0),
                SIMD3<Double>(0, fi, 0),
                SIMD3<Double>(cx, cy, 1)
            )
        }

        @inline(__always)
        func invIntrinsicK(_ i: Int, _ baseF: Double) -> simd_double3x3 {
            let invF = 1.0 / max(frameFocal(i, baseF), 1.0)
            let cx = frameSizes[i].width * 0.5
            let cy = frameSizes[i].height * 0.5
            return simd_double3x3(
                SIMD3<Double>(invF, 0, 0),
                SIMD3<Double>(0, invF, 0),
                SIMD3<Double>(-cx * invF, -cy * invF, 1)
            )
        }

        // 1. Initialize R_i ∈ SO(3) along a confidence-weighted Maximum Spanning Tree rooted at anchorIndex.
        //    For edge (a -> b) with H_{a->b} ≈ K_b R_b^T R_a K_a^{-1}, relative rotation is R_{rel} = R_b^T R_a.
        var rotations = [simd_double3x3](repeating: matrix_identity_double3x3, count: n)
        var visited = [Bool](repeating: false, count: n)
        visited[anchorIndex] = true

        var adj: [[(neighbor: Int, relR: simd_double3x3, weight: Double)]] = Array(repeating: [], count: n)
        for edge in edges {
            let a = edge.fromIndex
            let b = edge.toIndex
            let rawRel = invIntrinsicK(b, focal) * edge.homography * intrinsicK(a, focal)
            let relR = projectToSO3(rawRel) // ≈ R_b^T * R_a => R_a = R_b * relR, R_b = R_a * relR^T
            let weight = Double(edge.inlierCount) * 0.5 + max(0.05, edge.nccScore) * max(0.05, edge.overlapRatio) * 20.0
            adj[b].append((neighbor: a, relR: relR, weight: weight))
            adj[a].append((neighbor: b, relR: relR.transpose, weight: weight))
        }

        for _ in 1..<n {
            var bestParent = -1
            var bestChild = -1
            var bestRel = matrix_identity_double3x3
            var bestW = -Double.greatestFiniteMagnitude
            for u in 0..<n where visited[u] {
                for item in adj[u] where !visited[item.neighbor] {
                    if item.weight > bestW {
                        bestW = item.weight
                        bestParent = u
                        bestChild = item.neighbor
                        bestRel = item.relR
                    }
                }
            }
            guard bestParent >= 0, bestChild >= 0 else { break }
            visited[bestChild] = true
            rotations[bestChild] = projectToSO3(rotations[bestParent] * bestRel)
        }

        // 2. Gather matched RANSAC inlier correspondences across ALL edges (consecutive + cross-row).
        //    For low-texture / synthetic edges with fewer than 6 Harris matches, add a compact 3x3 grid
        //    of verified homography correspondences so LM remains rock-solid on every edge.
        var samples: [BundleResidualSample] = []
        samples.reserveCapacity(edges.count * 64)
        for edge in edges {
            let a = edge.fromIndex
            let b = edge.toIndex
            if edge.inlierMatches.count >= 6 {
                // Subsample evenly if an edge has an unusually huge match count (> 80) to keep LM < 5 ms.
                let strideStep = max(1, edge.inlierMatches.count / 80)
                var idx = 0
                while idx < edge.inlierMatches.count {
                    let m = edge.inlierMatches[idx]
                    samples.append(BundleResidualSample(
                        fromIndex: a,
                        toIndex: b,
                        fromPt: m.fromPoint,
                        toPt: m.toPoint,
                        weight: max(0.35, Double(m.confidence))
                    ))
                    idx += strideStep
                }
            } else {
                // Keep real inliers at full weight plus verified overlap anchors from `edge.homography`.
                for m in edge.inlierMatches {
                    samples.append(BundleResidualSample(
                        fromIndex: a,
                        toIndex: b,
                        fromPt: m.fromPoint,
                        toPt: m.toPoint,
                        weight: max(0.4, Double(m.confidence))
                    ))
                }
                let srcW = frameSizes[a].width
                let srcH = frameSizes[a].height
                let dstW = frameSizes[b].width
                let dstH = frameSizes[b].height
                for gy in 1...4 {
                    let sy = srcH * (Double(gy) / 5.0)
                    for gx in 1...4 {
                        let sx = srcW * (Double(gx) / 5.0)
                        let p = edge.homography * SIMD3<Double>(sx, sy, 1.0)
                        guard p.z > 1e-5 else { continue }
                        let dx = p.x / p.z
                        let dy = p.y / p.z
                        if dx >= dstW * 0.05 && dx <= dstW * 0.95 && dy >= dstH * 0.05 && dy <= dstH * 0.95 {
                            samples.append(BundleResidualSample(
                                fromIndex: a,
                                toIndex: b,
                                fromPt: SIMD2<Double>(sx, sy),
                                toPt: SIMD2<Double>(dx, dy),
                                weight: 0.45
                            ))
                        }
                    }
                }
            }
        }

        guard !samples.isEmpty, n >= 2 else {
            return (rotations, focal)
        }

        // Map frame index -> parameter block index (skipping anchored frame `anchorIndex`).
        var paramSlot = [Int](repeating: -1, count: n)
        var nextSlot = 0
        for i in 0..<n where i != anchorIndex {
            paramSlot[i] = nextSlot
            nextSlot += 3
        }
        let focalParamIndex = nextSlot
        let totalParams = focalParamIndex + 1

        // Huber threshold scaled to sensor size (~0.35% of longest edge, e.g., ~20 px at 6000 px, ~3 px at 800 px).
        let huberDelta = max(2.0, refLongest * 0.0035)
        let invNormPx = 1.0 / max(refLongest, 1.0)
        // Soft EXIF focal prior in log-focal space so narrow sweeps cannot drift focal length wildly.
        let focalPriorWeight = hasEXIFFocal ? 2.5 : 0.15

        @inline(__always)
        func reprojectionResidual(
            sample: BundleResidualSample,
            rotA: simd_double3x3,
            rotB: simd_double3x3,
            baseF: Double
        ) -> SIMD2<Double>? {
            let a = sample.fromIndex
            let b = sample.toIndex
            let fa = frameFocal(a, baseF)
            let fb = frameFocal(b, baseF)
            let ca = SIMD3<Double>(
                sample.fromPt.x - frameSizes[a].width * 0.5,
                sample.fromPt.y - frameSizes[a].height * 0.5,
                fa
            )
            let cb = rotB.transpose * (rotA * ca)
            guard cb.z > 1e-3 else { return nil }
            let predX = fb * (cb.x / cb.z) + frameSizes[b].width * 0.5
            let predY = fb * (cb.y / cb.z) + frameSizes[b].height * 0.5
            return SIMD2<Double>(predX - sample.toPt.x, predY - sample.toPt.y)
        }

        func evaluateCost(rots: [simd_double3x3], baseF: Double) -> Double {
            var total = 0.0
            for s in samples {
                guard let r = reprojectionResidual(
                    sample: s,
                    rotA: rots[s.fromIndex],
                    rotB: rots[s.toIndex],
                    baseF: baseF
                ) else {
                    total += s.weight * 10.0
                    continue
                }
                let e = simd_length(r)
                let huber: Double
                if e <= huberDelta {
                    huber = 0.5 * e * e
                } else {
                    huber = huberDelta * (e - 0.5 * huberDelta)
                }
                total += s.weight * huber * (invNormPx * invNormPx)
            }
            let logDiff = log(baseF / max(initialFocalPx, 1.0))
            total += 0.5 * focalPriorWeight * logDiff * logDiff
            return total
        }

        // 3. Damped Levenberg-Marquardt iterations over (R_i, log f).
        var currentCost = evaluateCost(rots: rotations, baseF: focal)
        var lambda = 1e-2
        let epsRot = 1e-5
        let epsLogF = 1e-4

        let rotPerturbations: [simd_double3x3] = [
            rodriguesMatrix(SIMD3<Double>(epsRot, 0, 0)),
            rodriguesMatrix(SIMD3<Double>(0, epsRot, 0)),
            rodriguesMatrix(SIMD3<Double>(0, 0, epsRot))
        ]

        var jtj = [Double](repeating: 0, count: totalParams * totalParams)
        var jtr = [Double](repeating: 0, count: totalParams)

        for _ in 0..<14 {
            for idx in 0..<jtj.count { jtj[idx] = 0 }
            for idx in 0..<jtr.count { jtr[idx] = 0 }

            let focalPerturbed = focal * exp(epsLogF)

            for s in samples {
                let a = s.fromIndex
                let b = s.toIndex
                let origA = rotations[a]
                let origB = rotations[b]
                guard let r0 = reprojectionResidual(sample: s, rotA: origA, rotB: origB, baseF: focal) else { continue }
                let err = simd_length(r0)
                let huberW = (err <= huberDelta) ? 1.0 : (huberDelta / max(err, 1e-9))
                let w = s.weight * huberW * (invNormPx * invNormPx)

                let slotA = paramSlot[a]
                let slotB = paramSlot[b]

                // Collect active parameter indices and 2-vector Jacobian columns directly without copying `rotations`.
                var activeCols: [(index: Int, jac: SIMD2<Double>)] = []
                activeCols.reserveCapacity(7)

                if slotA >= 0 {
                    for axis in 0..<3 {
                        let pertA = rotPerturbations[axis] * origA
                        if let rp = reprojectionResidual(sample: s, rotA: pertA, rotB: origB, baseF: focal) {
                            activeCols.append((slotA + axis, (rp - r0) / epsRot))
                        }
                    }
                }
                if slotB >= 0 {
                    for axis in 0..<3 {
                        let pertB = rotPerturbations[axis] * origB
                        if let rp = reprojectionResidual(sample: s, rotA: origA, rotB: pertB, baseF: focal) {
                            activeCols.append((slotB + axis, (rp - r0) / epsRot))
                        }
                    }
                }
                if let rpf = reprojectionResidual(sample: s, rotA: origA, rotB: origB, baseF: focalPerturbed) {
                    activeCols.append((focalParamIndex, (rpf - r0) / epsLogF))
                }

                // Accumulate symmetric normal equations (J^T W J) delta = -J^T W r.
                for p in 0..<activeCols.count {
                    let ci = activeCols[p].index
                    let ji = activeCols[p].jac
                    jtr[ci] -= w * simd_dot(ji, r0)
                    for q in p..<activeCols.count {
                        let cj = activeCols[q].index
                        let jj = activeCols[q].jac
                        let contrib = w * simd_dot(ji, jj)
                        jtj[ci * totalParams + cj] += contrib
                        if ci != cj {
                            jtj[cj * totalParams + ci] += contrib
                        }
                    }
                }
            }

            // Add log-focal EXIF prior normal equation contribution.
            let logDiff = log(focal / max(initialFocalPx, 1.0))
            jtj[focalParamIndex * totalParams + focalParamIndex] += focalPriorWeight
            jtr[focalParamIndex] -= focalPriorWeight * logDiff

            // Apply Levenberg-Marquardt diagonal damping.
            var dampedA = jtj
            for i in 0..<totalParams {
                let diag = dampedA[i * totalParams + i]
                dampedA[i * totalParams + i] = diag + lambda * max(diag, 1e-4) + 1e-7
            }

            guard let delta = PanoramaRegistrationEngine.solveLinearSystem(
                matrix: dampedA,
                rhs: jtr,
                dimension: totalParams
            ) else {
                lambda *= 5.0
                if lambda > 1e6 { break }
                continue
            }

            // Build candidate update on SO(3) and positive focal length.
            var candRots = rotations
            var maxStep = 0.0
            for i in 0..<n where paramSlot[i] >= 0 {
                let k = paramSlot[i]
                let omega = SIMD3<Double>(delta[k], delta[k + 1], delta[k + 2])
                let stepNorm = simd_length(omega)
                maxStep = max(maxStep, stepNorm)
                // Clamp single-iteration rotation step to 0.25 rad for stability.
                let clampedOmega = stepNorm > 0.25 ? omega * (0.25 / stepNorm) : omega
                candRots[i] = projectToSO3(rodriguesMatrix(clampedOmega) * rotations[i])
            }
            let dLogF = max(-0.20, min(0.20, delta[focalParamIndex]))
            maxStep = max(maxStep, abs(dLogF))
            let candFocal = max(fMin, min(fMax, focal * exp(dLogF)))

            let candCost = evaluateCost(rots: candRots, baseF: candFocal)
            if candCost < currentCost {
                rotations = candRots
                focal = candFocal
                let improvement = (currentCost - candCost) / max(currentCost, 1e-9)
                currentCost = candCost
                lambda = max(1e-5, lambda * 0.35)
                if improvement < 1e-5 || maxStep < 1e-5 {
                    break
                }
            } else {
                lambda *= 5.0
                if lambda > 1e6 { break }
            }
        }

        return (rotations, focal)
    }

    /// Brown & Lowe (2007) §5 Automatic Panorama Straightening.
    ///
    /// Computes the covariance matrix of camera horizontal X-vectors `C = sum(x_i x_i^T)` and finds
    /// the global vertical up/down axis as the eigenvector corresponding to the smallest eigenvalue,
    /// eliminating pitched handheld sinusoidal horizon waves across wide sweeps.
    private static func straightenHorizonWave(
        rotations: [simd_double3x3],
        isMultiRowGrid: Bool
    ) -> [simd_double3x3] {
        let n = rotations.count
        guard n >= 2 else { return rotations }

        var meanY = SIMD3<Double>.zero
        var meanZ = SIMD3<Double>.zero
        var cov = simd_double3x3(0)

        for r in rotations {
            let xVec = r.columns.0 // camera right axis in world
            let yVec = r.columns.1 // camera down axis in world (top-left coordinates)
            let zVec = r.columns.2 // camera optical viewing axis in world
            meanY += yVec
            meanZ += zVec
            cov.columns.0 += xVec * xVec.x
            cov.columns.1 += xVec * xVec.y
            cov.columns.2 += xVec * xVec.z
        }

        let meanYNorm = simd_length(meanY) > 1e-6 ? simd_normalize(meanY) : SIMD3<Double>(0, 1, 0)
        let meanZNorm = simd_length(meanZ) > 1e-6 ? simd_normalize(meanZ) : SIMD3<Double>(0, 0, 1)

        // Eigendecompose symmetric covariance matrix C (sorted ascending: lambda0 <= lambda1 <= lambda2).
        let (eigenvalues, eigenvectors) = symmetricEigen3x3(cov)

        // Select vertical axis `e_y` (pointing downward in top-left coordinates):
        // Brown & Lowe's `sum(x_i x_i^T)` is only rank-2 conditioned when the cameras span a genuinely
        // wide azimuth arc (`lambda1 / lambda2 >= 0.16`, ~90°+ horizontal sweep). On narrower / telephoto
        // sweeps (`15°–75°`), `sin(theta) ≈ theta` makes mild handheld wrist roll collinear with `x_z`,
        // which would otherwise hallucinate a large forward/backward pitch tilt in `YZ` and bow the horizon.
        // We therefore require strong rank-2 conditioning AND clamp any spurious pitch component along `meanZNorm`,
        // defaulting cleanly to the camera-averaged gravity axis `meanYNorm` on telephoto & medium sweeps.
        var eY = meanYNorm
        let conditioningRatio = eigenvalues.z > 1e-6 ? (eigenvalues.y / eigenvalues.z) : 0.0
        let requiredConditioning = isMultiRowGrid ? 0.20 : 0.16
        if conditioningRatio >= requiredConditioning {
            var candidate = eigenvectors.columns.0
            if simd_dot(candidate, meanYNorm) < 0 {
                candidate = -candidate
            }
            if simd_dot(candidate, meanYNorm) > 0.94 {
                // Limit forward/backward pitch deviation relative to meanYNorm to +/- ~5° so wrist-roll
                // correlation cannot introduce artificial U-shaped horizon curvature.
                let meanPitch = simd_dot(meanYNorm, meanZNorm)
                let candPitch = simd_dot(candidate, meanZNorm)
                let maxPitchDelta = 0.085
                if abs(candPitch - meanPitch) > maxPitchDelta {
                    let clampedPitch = meanPitch + (candPitch > meanPitch ? maxPitchDelta : -maxPitchDelta)
                    candidate -= meanZNorm * (candPitch - clampedPitch)
                }
                if simd_length(candidate) > 1e-6 {
                    eY = simd_normalize(candidate)
                }
            }
        }

        // Project mean viewing direction orthogonal to `eY` so panorama is centered at theta = 0.
        var projZ = meanZNorm - eY * simd_dot(meanZNorm, eY)
        if simd_length(projZ) < 1e-5 {
            projZ = SIMD3<Double>(0, 0, 1) - eY * eY.z
        }
        let eZ = simd_normalize(projZ)
        // Right-handed basis: eY × eZ = eX (matching (0,1,0) × (0,0,1) = (1,0,0)).
        let eX = simd_normalize(simd_cross(eY, eZ))
        let orthoY = simd_normalize(simd_cross(eZ, eX))

        // R_straighten has rows [eX^T; orthoY^T; eZ^T] so R_straighten * eX = (1,0,0), etc.
        let rStraighten = simd_double3x3(
            SIMD3<Double>(eX.x, orthoY.x, eZ.x),
            SIMD3<Double>(eX.y, orthoY.y, eZ.y),
            SIMD3<Double>(eX.z, orthoY.z, eZ.z)
        )

        return rotations.map { projectToSO3(rStraighten * $0) }
    }

    // MARK: - Exact 3×3 Lie Group & Linear Algebra Helpers

    /// Rodrigues exponential map `exp([w]_x) ∈ SO(3)`.
    private static func rodriguesMatrix(_ w: SIMD3<Double>) -> simd_double3x3 {
        let theta = simd_length(w)
        if theta < 1e-10 {
            return simd_double3x3(
                SIMD3<Double>(1, w.z, -w.y),
                SIMD3<Double>(-w.z, 1, w.x),
                SIMD3<Double>(w.y, -w.x, 1)
            )
        }
        let k = w / theta
        let c = cos(theta)
        let s = sin(theta)
        let t = 1.0 - c
        return simd_double3x3(
            SIMD3<Double>(t * k.x * k.x + c, t * k.x * k.y + s * k.z, t * k.x * k.z - s * k.y),
            SIMD3<Double>(t * k.x * k.y - s * k.z, t * k.y * k.y + c, t * k.y * k.z + s * k.x),
            SIMD3<Double>(t * k.x * k.z + s * k.y, t * k.y * k.z - s * k.x, t * k.z * k.z + c)
        )
    }

    /// Frobenius-optimal projection of an arbitrary 3×3 matrix onto `SO(3)` via polar decomposition
    /// `R = M * (M^T M)^{-1/2}` using exact Jacobi symmetric eigendecomposition.
    internal static func projectToSO3(_ m: simd_double3x3) -> simd_double3x3 {
        var a = m
        let detA = a.determinant
        if !detA.isFinite || abs(detA) < 1e-12 {
            return matrix_identity_double3x3
        }
        if detA < 0 {
            a = simd_double3x3(-a.columns.0, -a.columns.1, -a.columns.2)
        }
        let s = a.transpose * a
        let (evals, evecs) = symmetricEigen3x3(s)
        let invSqrt0 = 1.0 / sqrt(max(evals.x, 1e-12))
        let invSqrt1 = 1.0 / sqrt(max(evals.y, 1e-12))
        let invSqrt2 = 1.0 / sqrt(max(evals.z, 1e-12))
        let diagInvSqrt = simd_double3x3(
            SIMD3<Double>(invSqrt0, 0, 0),
            SIMD3<Double>(0, invSqrt1, 0),
            SIMD3<Double>(0, 0, invSqrt2)
        )
        let uInv = evecs * diagInvSqrt * evecs.transpose
        var r = a * uInv
        if r.determinant < 0 {
            r = simd_double3x3(-r.columns.0, -r.columns.1, -r.columns.2)
        }
        return r
    }

    /// Exact cyclic Jacobi eigendecomposition of a real symmetric 3×3 matrix.
    ///
    /// Returns eigenvalues `(λ0, λ1, λ2)` sorted ascending and orthonormal column eigenvectors `V`.
    private static func symmetricEigen3x3(_ sym: simd_double3x3) -> (values: SIMD3<Double>, vectors: simd_double3x3) {
        var a00 = sym.columns.0.x
        var a11 = sym.columns.1.y
        var a22 = sym.columns.2.z
        var a01 = 0.5 * (sym.columns.0.y + sym.columns.1.x)
        var a02 = 0.5 * (sym.columns.0.z + sym.columns.2.x)
        var a12 = 0.5 * (sym.columns.1.z + sym.columns.2.y)

        var v0 = SIMD3<Double>(1, 0, 0)
        var v1 = SIMD3<Double>(0, 1, 0)
        var v2 = SIMD3<Double>(0, 0, 1)

        func jacobiRotate(
            _ p: inout Double,
            _ q: inout Double,
            _ pq: inout Double,
            _ pr: inout Double,
            _ qr: inout Double,
            _ vp: inout SIMD3<Double>,
            _ vq: inout SIMD3<Double>
        ) {
            guard abs(pq) > 1e-14 else { return }
            let tau = (q - p) / (2.0 * pq)
            let t = (tau >= 0 ? 1.0 : -1.0) / (abs(tau) + sqrt(1.0 + tau * tau))
            let c = 1.0 / sqrt(1.0 + t * t)
            let s = t * c
            let newP = p - t * pq
            let newQ = q + t * pq
            let newPR = c * pr - s * qr
            let newQR = s * pr + c * qr
            p = newP
            q = newQ
            pq = 0.0
            pr = newPR
            qr = newQR
            let newVP = c * vp - s * vq
            let newVQ = s * vp + c * vq
            vp = newVP
            vq = newVQ
        }

        for _ in 0..<18 {
            jacobiRotate(&a00, &a11, &a01, &a02, &a12, &v0, &v1)
            jacobiRotate(&a00, &a22, &a02, &a01, &a12, &v0, &v2)
            jacobiRotate(&a11, &a22, &a12, &a01, &a02, &v1, &v2)
            if abs(a01) + abs(a02) + abs(a12) < 1e-13 {
                break
            }
        }

        var pairs: [(Double, SIMD3<Double>)] = [(a00, v0), (a11, v1), (a22, v2)]
        pairs.sort { $0.0 < $1.0 }
        let vecs = simd_double3x3(pairs[0].1, pairs[1].1, pairs[2].1)
        return (SIMD3<Double>(pairs[0].0, pairs[1].0, pairs[2].0), vecs)
    }

    // MARK: - Private Geometry & EXIF Helpers

    private static func estimateFocalLength35mm(assets: [PhotoAsset]) -> (focalMM: Double, hasEXIF: Bool) {
        let valid = assets
            .compactMap { $0.metadata.resolved35mmFocalLengthMM ?? $0.metadata.focalLengthMM }
            .filter { $0 >= 8.0 && $0 <= 1600.0 }
            .sorted()
        guard !valid.isEmpty else {
            return (35.0, false) // Standard default when EXIF focal length is absent.
        }
        return (valid[valid.count / 2], true)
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

    private static func safeInt(_ value: Double) -> Int {
        guard value.isFinite else { return 0 }
        let clamped = max(Double(Int.min / 2), min(Double(Int.max / 2), value))
        return Int(clamped)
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
                ), u.x.isFinite, u.y.isFinite else { continue }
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
                ), u.x.isFinite, u.y.isFinite else { continue }
                let dx = u.x - unrotatedCenterX
                let dy = u.y - unrotatedCenterY
                let rx = dx * cosH - dy * sinH
                let ry = dx * sinH + dy * cosH
                guard rx.isFinite, ry.isFinite else { continue }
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
