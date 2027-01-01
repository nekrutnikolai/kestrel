import Accelerate
import CoreGraphics
import Foundation
import Metal
import simd

/// Rendered 16-bit Display P3 tiled panorama pixel output prior to optional boundary warp,
/// auto-crop, and `CGImage` wrapping.
internal struct PanoramaRenderedOutput: Sendable {
    /// Display P3 16-bit RGBA pixel data (`width * height * 4` `UInt16` elements, premultipliedLast).
    var rgba16: [UInt16]
    /// Exact binary pixel coverage mask (`width * height` bytes; `1` = covered, `0` = warp border).
    var coverageMask: [UInt8]
    let width: Int
    let height: Int
}

/// GPU-accelerated Apple Silicon Metal tiled panorama warper and 6-level multi-band Laplacian
/// pyramid blender operating end-to-end at 16-bit precision.
///
/// Renders arbitrary-width panoramas (including `> 16384` px wide sweeps) in bounded overlapping
/// tiles (`2048 × 2048` inner + `96` px halo) so peak GPU texture allocations stay safely below
/// Metal's `16384` max texture dimension and Unified Memory working-set limits.
internal final class MetalPanoramaTileBlender: @unchecked Sendable {
    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue

    private let warpPipeline: MTLComputePipelineState
    private let seamWeightPipeline: MTLComputePipelineState
    private let downColorPipeline: MTLComputePipelineState
    private let downWeightPipeline: MTLComputePipelineState
    private let lapSubPipeline: MTLComputePipelineState
    private let clearRGBAPipeline: MTLComputePipelineState
    private let accumulatePipeline: MTLComputePipelineState
    private let normalizePipeline: MTLComputePipelineState
    private let collapsePipeline: MTLComputePipelineState
    private let linearToDisplayPipeline: MTLComputePipelineState

    /// Inner tile edge size in pixels (padded by `tilePadding` on each side for seamless 6-level pyramid blending).
    private let innerTileSize: Int = 2048
    /// Pyramid overlap halo in pixels on each side of a tile (`2^5 = 32`; `96` px covers 6 levels cleanly).
    private let tilePadding: Int = 96

    private struct TileSizeKey: Hashable {
        let padW: Int
        let padH: Int
    }

    /// Reusable set of 42 private pyramid working textures + shared 16-bit readback texture for one tile size.
    private struct PooledTileTextures {
        let levels: Int
        let levelSizes: [(Int, Int)]
        let frameGaussColor: [MTLTexture]
        let frameGaussWeight: [MTLTexture]
        let frameLapBand: [MTLTexture]
        let accumColorA: [MTLTexture]
        let accumColorB: [MTLTexture]
        let accumWeightA: [MTLTexture]
        let accumWeightB: [MTLTexture]
        let outputTileTex: MTLTexture
    }

    /// Bounded LRU pool of per-tile pyramid textures released automatically on completion or deinit.
    private final class TilePyramidPool: @unchecked Sendable {
        private static let maxEntries: Int = 2
        private var entries: [TileSizeKey: PooledTileTextures] = [:]
        private var lruOrder: [TileSizeKey] = []

        func acquire(
            padW: Int,
            padH: Int,
            allocator: (Int, Int) throws -> PooledTileTextures
        ) throws -> PooledTileTextures {
            let key = TileSizeKey(padW: padW, padH: padH)
            if let existing = entries[key] {
                if let idx = lruOrder.firstIndex(of: key) {
                    lruOrder.remove(at: idx)
                }
                lruOrder.append(key)
                return existing
            }
            while lruOrder.count >= Self.maxEntries {
                let oldest = lruOrder.removeFirst()
                entries.removeValue(forKey: oldest)
            }
            let created = try allocator(padW, padH)
            entries[key] = created
            lruOrder.append(key)
            return created
        }

        func releaseAll() {
            entries.removeAll(keepingCapacity: false)
            lruOrder.removeAll(keepingCapacity: false)
        }

        deinit {
            releaseAll()
        }
    }

    /// Compiles all panorama compute pipelines on the provided Metal device.
    ///
    /// Args:
    ///   device: Active Apple Silicon `MTLDevice`.
    ///   commandQueue: Command queue created from `device`.
    ///
    /// Throws:
    ///   `PanoramaError.renderFailed` if shader compilation or compute pipeline creation fails.
    init(device: MTLDevice, commandQueue: MTLCommandQueue) throws {
        self.device = device
        self.commandQueue = commandQueue

        let library: MTLLibrary
        do {
            library = try device.makeLibrary(source: PanoramaShaders.source, options: nil)
        } catch {
            throw PanoramaError.renderFailed("Metal panorama shader compilation failed: \(error.localizedDescription)")
        }

        func makePipeline(_ name: String) throws -> MTLComputePipelineState {
            guard let fn = library.makeFunction(name: name) else {
                throw PanoramaError.renderFailed("Missing Metal panorama kernel '\(name)'.")
            }
            do {
                return try device.makeComputePipelineState(function: fn)
            } catch {
                throw PanoramaError.renderFailed("Failed to build pipeline '\(name)': \(error.localizedDescription)")
            }
        }

        self.warpPipeline = try makePipeline("panoWarpFrame")
        self.seamWeightPipeline = try makePipeline("panoBuildSeamWeight")
        self.downColorPipeline = try makePipeline("panoGaussianDownsampleColor")
        self.downWeightPipeline = try makePipeline("panoGaussianDownsampleWeight")
        self.lapSubPipeline = try makePipeline("panoLaplacianSub")
        self.clearRGBAPipeline = try makePipeline("panoClearRGBA")
        self.accumulatePipeline = try makePipeline("panoPyramidAccumulate")
        self.normalizePipeline = try makePipeline("panoPyramidNormalize")
        self.collapsePipeline = try makePipeline("panoPyramidCollapse")
        self.linearToDisplayPipeline = try makePipeline("panoLinearToDisplayRGBA16")
    }

    /// Warps and multi-band blends all source frames into a full-resolution 16-bit Display P3 output buffer,
    /// streaming full-sensor source frames on demand column-by-column (`tx` outer, `ty` inner) and immediately
    /// evicting frames once tile columns pass their right canvas boundary.
    ///
    /// Args:
    ///   frameLoader: Async loader returning the full-resolution source `CGImage` for frame `index`.
    ///   layout: Resolved panorama canvas layout with gains and vignette parameters populated.
    ///   seamMap: Global Graph-Cut optimal seam ownership map.
    ///   onTileProgress: Optional progress callback `[0, 1]` emitted after each completed tile.
    ///
    /// Returns:
    ///   A `PanoramaRenderedOutput` containing 16-bit Display P3 RGBA pixels and exact coverage mask.
    ///
    /// Throws:
    ///   `CancellationError` or `PanoramaError.renderFailed`.
    func render(
        frameLoader: (Int) async throws -> CGImage,
        layout: PanoramaCanvasLayout,
        seamMap: PanoramaSeamMap,
        onTileProgress: (Double) -> Void = { _ in }
    ) async throws -> PanoramaRenderedOutput {
        try Task.checkCancellation()
        let outW = layout.canvasWidth
        let outH = layout.canvasHeight
        guard outW > 0, outH > 0 else {
            throw PanoramaError.invalidCanvasBounds(width: outW, height: outH)
        }

        // Upload global seam ownership map once to a shared `.r32Sint` texture.
        let seamTex = try uploadSeamTexture(seamMap)

        // Lazily decode & upload 16-bit full-sensor source frames on demand, capping simultaneous
        // uploaded textures to the active column working set (3 on single-row sweeps) and evicting
        // frames immediately once tile columns pass `maxX`.
        var uploadedFrames: [Int: MTLTexture] = [:]
        var uploadLRU: [Int] = []

        func sourceTexture(for index: Int, minCapacity: Int) async throws -> MTLTexture {
            if let cached = uploadedFrames[index] {
                if let pos = uploadLRU.firstIndex(of: index) {
                    uploadLRU.remove(at: pos)
                }
                uploadLRU.append(index)
                return cached
            }
            let capacity = max(3, minCapacity)
            while uploadLRU.count >= capacity {
                let oldest = uploadLRU.removeFirst()
                uploadedFrames.removeValue(forKey: oldest)
            }
            let cgImage = try await frameLoader(index)
            let tex = try uploadCGImageAsRGBA16Texture(cgImage)
            uploadedFrames[index] = tex
            uploadLRU.append(index)
            return tex
        }

        var outputRGBA16 = [UInt16](repeating: 0, count: outW * outH * 4)
        var coverageMask = [UInt8](repeating: 0, count: outW * outH)

        // Reuse the 42 private pyramid textures + output readback texture across tiles of matching
        // dimensions, releasing all pooled GPU memory immediately on completion, error, or cancellation.
        let pyramidPool = TilePyramidPool()
        defer {
            pyramidPool.releaseAll()
            uploadedFrames.removeAll(keepingCapacity: false)
            uploadLRU.removeAll(keepingCapacity: false)
        }

        let tilesX = max(1, (outW + innerTileSize - 1) / innerTileSize)
        let tilesY = max(1, (outH + innerTileSize - 1) / innerTileSize)
        let totalTiles = tilesX * tilesY
        var completedTiles = 0

        // Column-major traversal (`tx` outer, `ty` inner): keeps only the 2–3 frames intersecting
        // the current horizontal column resident in Unified Memory across 12+ frame 40 MP sweeps.
        for tx in 0..<tilesX {
            let innerX0 = tx * innerTileSize
            let innerW = min(innerTileSize, outW - innerX0)
            let padX0 = max(0, innerX0 - tilePadding)
            let padX1 = min(outW, innerX0 + innerW + tilePadding)
            let padW = padX1 - padX0

            let colMinX = Double(padX0)
            let expired = uploadedFrames.keys.filter { idx in
                idx < layout.frames.count && Double(layout.frames[idx].canvasBounds.maxX) < colMinX
            }
            if !expired.isEmpty {
                for idx in expired {
                    uploadedFrames.removeValue(forKey: idx)
                    uploadLRU.removeAll { $0 == idx }
                }
            }

            for ty in 0..<tilesY {
                try Task.checkCancellation()

                let innerY0 = ty * innerTileSize
                let innerH = min(innerTileSize, outH - innerY0)
                let padY0 = max(0, innerY0 - tilePadding)
                let padY1 = min(outH, innerY0 + innerH + tilePadding)
                let padH = padY1 - padY0

                let paddedTileRect = CGRect(x: padX0, y: padY0, width: padW, height: padH)
                let intersectingFrames = layout.frames.filter { $0.canvasBounds.intersects(paddedTileRect) }

                if !intersectingFrames.isEmpty {
                    var frameTextures: [(PanoramaFrameGeometry, MTLTexture)] = []
                    frameTextures.reserveCapacity(intersectingFrames.count)
                    for frame in intersectingFrames {
                        frameTextures.append((
                            frame,
                            try await sourceTexture(for: frame.index, minCapacity: intersectingFrames.count)
                        ))
                    }

                    let tilePixels = try await renderSingleTile(
                        padX0: padX0,
                        padY0: padY0,
                        padW: padW,
                        padH: padH,
                        frameTextures: frameTextures,
                        layout: layout,
                        seamMap: seamMap,
                        seamTex: seamTex,
                        pyramidPool: pyramidPool
                    )

                    // Copy unpadded inner region into final 16-bit output buffer and exact coverage mask.
                    let localOffsetX = innerX0 - padX0
                    let localOffsetY = innerY0 - padY0
                    tilePixels.withUnsafeBufferPointer { srcPtr in
                        outputRGBA16.withUnsafeMutableBufferPointer { dstPtr in
                            coverageMask.withUnsafeMutableBufferPointer { covPtr in
                                for row in 0..<innerH {
                                    let srcRowStart = ((localOffsetY + row) * padW + localOffsetX) * 4
                                    let dstRowStart = ((innerY0 + row) * outW + innerX0) * 4
                                    let covRowStart = (innerY0 + row) * outW + innerX0

                                    for col in 0..<innerW {
                                        let s = srcRowStart + col * 4
                                        let d = dstRowStart + col * 4
                                        let alpha = srcPtr[s + 3]
                                        dstPtr[d + 0] = srcPtr[s + 0]
                                        dstPtr[d + 1] = srcPtr[s + 1]
                                        dstPtr[d + 2] = srcPtr[s + 2]
                                        dstPtr[d + 3] = alpha > 0 ? 65535 : 0
                                        covPtr[covRowStart + col] = alpha > 32767 ? 1 : 0
                                    }
                                }
                            }
                        }
                    }
                }

                completedTiles += 1
                onTileProgress(Double(completedTiles) / Double(totalTiles))
            }
        }

        uploadedFrames.removeAll()
        uploadLRU.removeAll()

        return PanoramaRenderedOutput(
            rgba16: outputRGBA16,
            coverageMask: coverageMask,
            width: outW,
            height: outH
        )
    }

    private func makePooledTileTextures(padW: Int, padH: Int) throws -> PooledTileTextures {
        // 6-level Burt-Adelson Laplacian pyramid while keeping coarsest >= 8 px (2x wider smooth sky transitions).
        let minDim = min(padW, padH)
        var levels = 1
        var d = minDim
        while levels < 6 && d >= 16 {
            d /= 2
            levels += 1
        }

        var levelSizes: [(Int, Int)] = []
        var lw = padW
        var lh = padH
        for _ in 0..<levels {
            levelSizes.append((lw, lh))
            lw = max(1, (lw + 1) / 2)
            lh = max(1, (lh + 1) / 2)
        }

        var frameGaussColor: [MTLTexture] = []
        var frameGaussWeight: [MTLTexture] = []
        var frameLapBand: [MTLTexture] = []
        var accumColorA: [MTLTexture] = []
        var accumColorB: [MTLTexture] = []
        var accumWeightA: [MTLTexture] = []
        var accumWeightB: [MTLTexture] = []

        for (w, h) in levelSizes {
            frameGaussColor.append(try makePrivateTexture(width: w, height: h, format: .rgba16Float))
            frameGaussWeight.append(try makePrivateTexture(width: w, height: h, format: .r16Float))
            frameLapBand.append(try makePrivateTexture(width: w, height: h, format: .rgba16Float))
            accumColorA.append(try makePrivateTexture(width: w, height: h, format: .rgba16Float))
            accumColorB.append(try makePrivateTexture(width: w, height: h, format: .rgba16Float))
            accumWeightA.append(try makePrivateTexture(width: w, height: h, format: .r16Float))
            accumWeightB.append(try makePrivateTexture(width: w, height: h, format: .r16Float))
        }

        let outDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Unorm,
            width: padW,
            height: padH,
            mipmapped: false
        )
        outDesc.usage = [.shaderWrite, .shaderRead]
        outDesc.storageMode = .shared
        guard let outputTileTex = device.makeTexture(descriptor: outDesc) else {
            throw PanoramaError.renderFailed("Unable to allocate shared 16-bit output tile texture.")
        }

        return PooledTileTextures(
            levels: levels,
            levelSizes: levelSizes,
            frameGaussColor: frameGaussColor,
            frameGaussWeight: frameGaussWeight,
            frameLapBand: frameLapBand,
            accumColorA: accumColorA,
            accumColorB: accumColorB,
            accumWeightA: accumWeightA,
            accumWeightB: accumWeightB,
            outputTileTex: outputTileTex
        )
    }

    private func renderSingleTile(
        padX0: Int,
        padY0: Int,
        padW: Int,
        padH: Int,
        frameTextures: [(PanoramaFrameGeometry, MTLTexture)],
        layout: PanoramaCanvasLayout,
        seamMap: PanoramaSeamMap,
        seamTex: MTLTexture,
        pyramidPool: TilePyramidPool
    ) async throws -> [UInt16] {
        let pooled = try pyramidPool.acquire(padW: padW, padH: padH) { w, h in
            try self.makePooledTileTextures(padW: w, padH: h)
        }
        let levels = pooled.levels
        let levelSizes = pooled.levelSizes
        let frameGaussColor = pooled.frameGaussColor
        let frameGaussWeight = pooled.frameGaussWeight
        let frameLapBand = pooled.frameLapBand
        let accumColorA = pooled.accumColorA
        let accumColorB = pooled.accumColorB
        let accumWeightA = pooled.accumWeightA
        let accumWeightB = pooled.accumWeightB
        let outputTileTex = pooled.outputTileTex

        guard let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeComputeCommandEncoder() else {
            throw PanoramaError.renderFailed("Unable to create Metal compute command buffer.")
        }

        // 1. Clear initial accumulators A.
        for l in 0..<levels {
            let (w, h) = levelSizes[l]
            encodeDispatch(encoder, pipeline: clearRGBAPipeline, width: w, height: h) { enc in
                enc.setTexture(accumColorA[l], index: 0)
            }
            encodeDispatch(encoder, pipeline: clearRGBAPipeline, width: w, height: h) { enc in
                enc.setTexture(accumWeightA[l], index: 0)
            }
        }

        // 2. Stream each intersecting frame: Catmull-Rom warp -> smooth seam weight -> 6-level pyramid -> accumulate.
        let projCode = PanoramaProjectionCode(resolved: layout.resolvedProjection).rawValue
        let cosH = Float(cos(layout.horizonRadians))
        let sinH = Float(sin(layout.horizonRadians))
        let vignette = layout.vignette
        var pingPong = false // false: read A, write B; true: read B, write A

        for (frame, srcTex) in frameTextures {
            let actualW = srcTex.width
            let actualH = srcTex.height
            let scaleX = Double(actualW) / Double(max(1, frame.sourceWidth))
            let scaleY = Double(actualH) / Double(max(1, frame.sourceHeight))

            let invMatrix: simd_double3x3
            if layout.resolvedProjection == .planar || layout.resolvedProjection == .auto {
                let toActual = simd_double3x3(
                    SIMD3<Double>(scaleX, 0, 0),
                    SIMD3<Double>(0, scaleY, 0),
                    SIMD3<Double>(0, 0, 1)
                )
                invMatrix = toActual * frame.inverseHomography
            } else {
                invMatrix = frame.rotationMatrix.transpose
            }

            let halfW = Double(actualW) * 0.5
            let halfH = Double(actualH) * 0.5
            let invHalfDiagSq = Float(1.0 / max(1.0, halfW * halfW + halfH * halfH))

            var warpU = PanoramaWarpUniforms(
                invHCol0: SIMD4<Float>(Float(invMatrix.columns.0.x), Float(invMatrix.columns.0.y), Float(invMatrix.columns.0.z), 0),
                invHCol1: SIMD4<Float>(Float(invMatrix.columns.1.x), Float(invMatrix.columns.1.y), Float(invMatrix.columns.1.z), 0),
                invHCol2: SIMD4<Float>(Float(invMatrix.columns.2.x), Float(invMatrix.columns.2.y), Float(invMatrix.columns.2.z), 0),
                gainAndScale: SIMD4<Float>(frame.linearGain.x, frame.linearGain.y, frame.linearGain.z, Float(frame.frameScale)),
                projParams: SIMD4<Float>(
                    Float(layout.focalLengthPixels),
                    Float(frame.sourceFocalLengthPixels * scaleX),
                    Float(frame.sourceFocalLengthPixels * scaleY),
                    0
                ),
                rollAndHorizon: SIMD4<Float>(0, cosH, sinH, 0),
                canvasCenters: SIMD4<Float>(
                    Float(layout.canvasCenterX),
                    Float(layout.canvasCenterY),
                    Float(layout.unrotatedCenterX),
                    Float(layout.unrotatedCenterY)
                ),
                vignetteParams: SIMD4<Float>(vignette.c1, vignette.c2, invHalfDiagSq, 0),
                tileAndSrc: SIMD4<Int32>(Int32(padX0), Int32(padY0), Int32(actualW), Int32(actualH)),
                modeAndFlags: SIMD4<Int32>(projCode, Int32(padW), Int32(padH), 0)
            )

            // Warp 16-bit source frame into level-0 linear RGBA16Float texture with Catmull-Rom + vignette + gain.
            encodeDispatch(encoder, pipeline: warpPipeline, width: padW, height: padH) { enc in
                enc.setTexture(srcTex, index: 0)
                enc.setTexture(frameGaussColor[0], index: 1)
                enc.setBytes(&warpU, length: MemoryLayout<PanoramaWarpUniforms>.stride, index: 0)
            }

            // Build smooth bilinear level-0 seam weight from global seam ownership texture,
            // scaling dynamically against `layout` so Pass-1 seam maps stay 1:1 on upscaled canvases.
            let canvasToSeamScaleX = Float(seamMap.width) / Float(max(1, layout.canvasWidth))
            let canvasToSeamScaleY = Float(seamMap.height) / Float(max(1, layout.canvasHeight))
            var seamU = PanoramaSeamMaskUniforms(
                tileOriginAndSize: SIMD4<Int32>(Int32(padX0), Int32(padY0), Int32(padW), Int32(padH)),
                seamSizeAndFrame: SIMD4<Int32>(Int32(seamMap.width), Int32(seamMap.height), Int32(frame.index), 0),
                canvasToSeamScale: SIMD4<Float>(canvasToSeamScaleX, canvasToSeamScaleY, 0, 0)
            )
            encodeDispatch(encoder, pipeline: seamWeightPipeline, width: padW, height: padH) { enc in
                enc.setTexture(frameGaussColor[0], index: 0)
                enc.setTexture(seamTex, index: 1)
                enc.setTexture(frameGaussWeight[0], index: 2)
                enc.setBytes(&seamU, length: MemoryLayout<PanoramaSeamMaskUniforms>.stride, index: 0)
            }

            // Downsample color & seam weight Gaussian pyramids (5x5 REDUCE).
            for l in 1..<levels {
                let (w, h) = levelSizes[l]
                encodeDispatch(encoder, pipeline: downColorPipeline, width: w, height: h) { enc in
                    enc.setTexture(frameGaussColor[l - 1], index: 0)
                    enc.setTexture(frameGaussColor[l], index: 1)
                }
                encodeDispatch(encoder, pipeline: downWeightPipeline, width: w, height: h) { enc in
                    enc.setTexture(frameGaussWeight[l - 1], index: 0)
                    enc.setTexture(frameGaussWeight[l], index: 1)
                }
            }

            // Compute Laplacian bands L[l] = G[l] - EXPAND_5x5(G[l+1]).
            for l in 0..<(levels - 1) {
                let (w, h) = levelSizes[l]
                encodeDispatch(encoder, pipeline: lapSubPipeline, width: w, height: h) { enc in
                    enc.setTexture(frameGaussColor[l], index: 0)
                    enc.setTexture(frameGaussColor[l + 1], index: 1)
                    enc.setTexture(frameLapBand[l], index: 2)
                }
            }

            // Accumulate all bands into ping-pong accumulators.
            let prevC = pingPong ? accumColorB : accumColorA
            let prevW = pingPong ? accumWeightB : accumWeightA
            let nextC = pingPong ? accumColorA : accumColorB
            let nextW = pingPong ? accumWeightA : accumWeightB

            for l in 0..<levels {
                let (w, h) = levelSizes[l]
                let bandTex = (l == levels - 1) ? frameGaussColor[l] : frameLapBand[l]
                encodeDispatch(encoder, pipeline: accumulatePipeline, width: w, height: h) { enc in
                    enc.setTexture(bandTex, index: 0)
                    enc.setTexture(frameGaussWeight[l], index: 1)
                    enc.setTexture(prevC[l], index: 2)
                    enc.setTexture(prevW[l], index: 3)
                    enc.setTexture(nextC[l], index: 4)
                    enc.setTexture(nextW[l], index: 5)
                }
            }
            pingPong.toggle()
        }

        // 3. Normalize accumulated pyramid bands into `frameLapBand`.
        let finalC = pingPong ? accumColorB : accumColorA
        let finalW = pingPong ? accumWeightB : accumWeightA
        for l in 0..<levels {
            let (w, h) = levelSizes[l]
            encodeDispatch(encoder, pipeline: normalizePipeline, width: w, height: h) { enc in
                enc.setTexture(finalC[l], index: 0)
                enc.setTexture(finalW[l], index: 1)
                enc.setTexture(frameLapBand[l], index: 2)
            }
        }

        // 4. Collapse coarsest-to-finest pyramid using Burt-Adelson 5x5 EXPAND into `frameGaussColor[0]`.
        var reconstructedCoarse = frameLapBand[levels - 1]
        if levels == 1 {
            reconstructedCoarse = frameLapBand[0]
        } else {
            for l in stride(from: levels - 2, through: 0, by: -1) {
                let (w, h) = levelSizes[l]
                let targetOut = frameGaussColor[l]
                encodeDispatch(encoder, pipeline: collapsePipeline, width: w, height: h) { enc in
                    enc.setTexture(frameLapBand[l], index: 0)
                    enc.setTexture(reconstructedCoarse, index: 1)
                    enc.setTexture(targetOut, index: 2)
                }
                reconstructedCoarse = targetOut
            }
        }

        // 5. Convert final reconstructed linear tile to 16-bit Display P3 RGBA16Unorm.
        encodeDispatch(encoder, pipeline: linearToDisplayPipeline, width: padW, height: padH) { enc in
            enc.setTexture(reconstructedCoarse, index: 0)
            enc.setTexture(outputTileTex, index: 1)
        }

        encoder.endEncoding()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            commandBuffer.addCompletedHandler { cb in
                if cb.status == .error || cb.error != nil {
                    let msg = cb.error?.localizedDescription ?? "Unknown Metal execution failure"
                    continuation.resume(throwing: PanoramaError.renderFailed(msg))
                } else {
                    continuation.resume()
                }
            }
            commandBuffer.commit()
        }

        var pixels = [UInt16](repeating: 0, count: padW * padH * 4)
        pixels.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            outputTileTex.getBytes(
                base,
                bytesPerRow: padW * 8,
                from: MTLRegionMake2D(0, 0, padW, padH),
                mipmapLevel: 0
            )
        }
        return pixels
    }

    private func encodeDispatch(
        _ encoder: MTLComputeCommandEncoder,
        pipeline: MTLComputePipelineState,
        width: Int,
        height: Int,
        configure: (MTLComputeCommandEncoder) -> Void
    ) {
        encoder.setComputePipelineState(pipeline)
        configure(encoder)
        let tgW = min(16, max(1, pipeline.threadExecutionWidth))
        let tgH = min(16, max(1, pipeline.maxTotalThreadsPerThreadgroup / tgW))
        let groupsX = (width + tgW - 1) / tgW
        let groupsY = (height + tgH - 1) / tgH
        encoder.dispatchThreadgroups(
            MTLSize(width: groupsX, height: groupsY, depth: 1),
            threadsPerThreadgroup: MTLSize(width: tgW, height: tgH, depth: 1)
        )
    }

    private func makePrivateTexture(width: Int, height: Int, format: MTLPixelFormat) throws -> MTLTexture {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: format,
            width: max(1, width),
            height: max(1, height),
            mipmapped: false
        )
        desc.usage = [.shaderRead, .shaderWrite]
        desc.storageMode = .private
        guard let tex = device.makeTexture(descriptor: desc) else {
            throw PanoramaError.renderFailed("Unable to allocate private Metal texture (\(width) × \(height)).")
        }
        return tex
    }

    private func uploadSeamTexture(_ seamMap: PanoramaSeamMap) throws -> MTLTexture {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r32Sint,
            width: seamMap.width,
            height: seamMap.height,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: desc) else {
            throw PanoramaError.renderFailed("Unable to allocate Metal seam ownership texture.")
        }
        seamMap.owners.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            tex.replace(
                region: MTLRegionMake2D(0, 0, seamMap.width, seamMap.height),
                mipmapLevel: 0,
                withBytes: base,
                bytesPerRow: seamMap.width * MemoryLayout<Int32>.stride
            )
        }
        return tex
    }

    /// Uploads a source `CGImage` (8-bit or 16-bit) into a `.rgba16Unorm` Display P3 Metal texture
    /// inside an `autoreleasepool` so 16-bit RAW highlights and sky gradients preserve full precision.
    ///
    /// Uses a zero-copy `MTLBuffer`-backed linear texture on Apple Silicon Unified Memory when
    /// supported, cutting transient 40 MP frame upload RAM in half before falling back cleanly.
    private func uploadCGImageAsRGBA16Texture(_ cgImage: CGImage) throws -> MTLTexture {
        let srcW = cgImage.width
        let srcH = cgImage.height
        guard srcW > 0, srcH > 0 else {
            throw PanoramaError.renderFailed("Source panorama frame has invalid dimensions (\(srcW) × \(srcH)).")
        }

        // Clamp to Metal's 16,384 px 2D texture limit so oversized frames never crash texture allocation.
        let maxMetalDim = TextureUploadHelper.maxMetalTextureDimension
        let w: Int
        let h: Int
        let scaled: Bool
        if max(srcW, srcH) > maxMetalDim {
            let scale = Double(maxMetalDim) / Double(max(srcW, srcH))
            w = max(1, min(maxMetalDim, Int((Double(srcW) * scale).rounded())))
            h = max(1, min(maxMetalDim, Int((Double(srcH) * scale).rounded())))
            scaled = true
        } else {
            w = srcW
            h = srcH
            scaled = false
        }

        let colorSpace = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue
        )

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Unorm,
            width: w,
            height: h,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        desc.storageMode = .shared

        // Zero-copy Apple Silicon path: rasterize directly into the shared MTLBuffer backing the texture.
        let alignment = max(16, device.minimumLinearTextureAlignment(for: .rgba16Unorm))
        let rawBytesPerRow = w * 8
        let alignedBytesPerRow = ((rawBytesPerRow + alignment - 1) / alignment) * alignment
        let totalBytes = alignedBytesPerRow * h
        if totalBytes > 0,
           totalBytes <= device.maxBufferLength,
           let backingBuffer = device.makeBuffer(length: totalBytes, options: .storageModeShared),
           let linearTex = backingBuffer.makeTexture(
               descriptor: desc,
               offset: 0,
               bytesPerRow: alignedBytesPerRow
           ) {
            let drewDirectly: Bool = autoreleasepool {
                guard let ctx = CGContext(
                    data: backingBuffer.contents(),
                    width: w,
                    height: h,
                    bitsPerComponent: 16,
                    bytesPerRow: alignedBytesPerRow,
                    space: colorSpace,
                    bitmapInfo: bitmapInfo.rawValue
                ) else {
                    return false
                }
                ctx.interpolationQuality = scaled ? .high : .none
                ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
                return true
            }
            if drewDirectly {
                return linearTex
            }
        }

        // Standard fallback: rasterize into packed [UInt16] and upload via `replace`.
        var rgba16 = [UInt16](repeating: 0, count: w * h * 4)
        let ok: Bool = autoreleasepool {
            rgba16.withUnsafeMutableBytes { buf in
                guard let base = buf.baseAddress,
                      let ctx = CGContext(
                          data: base,
                          width: w,
                          height: h,
                          bitsPerComponent: 16,
                          bytesPerRow: w * 8,
                          space: colorSpace,
                          bitmapInfo: bitmapInfo.rawValue
                      ) else {
                    return false
                }
                ctx.interpolationQuality = scaled ? .high : .none
                ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
                return true
            }
        }
        guard ok else {
            throw PanoramaError.renderFailed("Unable to rasterize 16-bit source frame for Metal upload.")
        }

        guard let tex = device.makeTexture(descriptor: desc) else {
            throw PanoramaError.renderFailed("Unable to allocate 16-bit Metal source texture (\(w) × \(h)).")
        }
        rgba16.withUnsafeBytes { buf in
            guard let base = buf.baseAddress else { return }
            tex.replace(
                region: MTLRegionMake2D(0, 0, w, h),
                mipmapLevel: 0,
                withBytes: base,
                bytesPerRow: w * 8
            )
        }
        return tex
    }
}

/// Pure CPU (`Accelerate` / CoreGraphics) 16-bit tiled panorama warper and 6-level Burt–Adelson
/// Laplacian pyramid blender used automatically when `MTLCreateSystemDefaultDevice() == nil`
/// (e.g., headless CI environments).
internal enum CPUPanoramaTileBlender {
    private static let innerTileSize: Int = 1024
    private static let tilePadding: Int = 96

    /// Warps and multi-band blends all source frames on CPU with identical 16-bit projection,
    /// Catmull-Rom bicubic sampling, radial vignette, smooth seam-weight, and 6-level pyramid math,
    /// streaming source frames column-by-column via `frameLoader`.
    ///
    /// Args:
    ///   frameLoader: Async loader returning the full-resolution source `CGImage` for frame `index`.
    ///   layout: Resolved panorama canvas layout with gains and vignette populated.
    ///   seamMap: Global Graph-Cut optimal seam ownership map.
    ///   onTileProgress: Optional progress callback `[0, 1]` emitted after each completed tile.
    ///
    /// Returns:
    ///   A `PanoramaRenderedOutput` containing 16-bit Display P3 RGBA pixels and exact coverage mask.
    ///
    /// Throws:
    ///   `CancellationError` or `PanoramaError.renderFailed`.
    static func render(
        frameLoader: (Int) async throws -> CGImage,
        layout: PanoramaCanvasLayout,
        seamMap: PanoramaSeamMap,
        onTileProgress: (Double) -> Void = { _ in }
    ) async throws -> PanoramaRenderedOutput {
        try Task.checkCancellation()
        let outW = layout.canvasWidth
        let outH = layout.canvasHeight
        guard outW > 0, outH > 0 else {
            throw PanoramaError.invalidCanvasBounds(width: outW, height: outH)
        }

        // Stream source linear images column-by-column with a bounded cache and immediate left-edge eviction.
        var linearCache: [Int: PanoramaLinearImage] = [:]
        var lru: [Int] = []

        func linearFrame(_ idx: Int, minCapacity: Int) async throws -> PanoramaLinearImage {
            if let existing = linearCache[idx] {
                if let p = lru.firstIndex(of: idx) { lru.remove(at: p) }
                lru.append(idx)
                return existing
            }
            let capacity = max(3, minCapacity)
            while lru.count >= capacity {
                let oldest = lru.removeFirst()
                linearCache.removeValue(forKey: oldest)
            }
            let cgImage = try await frameLoader(idx)
            guard let img = PanoramaLinearImage.from(cgImage: cgImage) else {
                throw PanoramaError.renderFailed("CPU fallback failed to decode frame \(idx).")
            }
            linearCache[idx] = img
            lru.append(idx)
            return img
        }

        var outputRGBA16 = [UInt16](repeating: 0, count: outW * outH * 4)
        var coverageMask = [UInt8](repeating: 0, count: outW * outH)

        let tilesX = max(1, (outW + innerTileSize - 1) / innerTileSize)
        let tilesY = max(1, (outH + innerTileSize - 1) / innerTileSize)
        let totalTiles = tilesX * tilesY
        var doneTiles = 0

        for tx in 0..<tilesX {
            let innerX0 = tx * innerTileSize
            let innerW = min(innerTileSize, outW - innerX0)
            let padX0 = max(0, innerX0 - tilePadding)
            let padX1 = min(outW, innerX0 + innerW + tilePadding)
            let padW = padX1 - padX0

            let colMinX = Double(padX0)
            let expired = linearCache.keys.filter { idx in
                idx < layout.frames.count && Double(layout.frames[idx].canvasBounds.maxX) < colMinX
            }
            for idx in expired {
                linearCache.removeValue(forKey: idx)
                lru.removeAll { $0 == idx }
            }

            for ty in 0..<tilesY {
                try Task.checkCancellation()

                let innerY0 = ty * innerTileSize
                let innerH = min(innerTileSize, outH - innerY0)
                let padY0 = max(0, innerY0 - tilePadding)
                let padY1 = min(outH, innerY0 + innerH + tilePadding)
                let padH = padY1 - padY0

                let tileRect = CGRect(x: padX0, y: padY0, width: padW, height: padH)
                let activeFrames = layout.frames.filter { $0.canvasBounds.intersects(tileRect) }

                if !activeFrames.isEmpty {
                    var loadedFrames: [(PanoramaFrameGeometry, PanoramaLinearImage)] = []
                    loadedFrames.reserveCapacity(activeFrames.count)
                    for frame in activeFrames {
                        loadedFrames.append((
                            frame,
                            try await linearFrame(frame.index, minCapacity: activeFrames.count)
                        ))
                    }

                    let tileLinear = try blendSingleTileCPU(
                        padX0: padX0,
                        padY0: padY0,
                        padW: padW,
                        padH: padH,
                        loadedFrames: loadedFrames,
                        layout: layout,
                        seamMap: seamMap
                    )

                    let offsetX = innerX0 - padX0
                    let offsetY = innerY0 - padY0
                    for row in 0..<innerH {
                        let dstRow = (innerY0 + row) * outW + innerX0
                        let srcRow = (offsetY + row) * padW + offsetX
                        for col in 0..<innerW {
                            let sBase = (srcRow + col) * 4
                            let dBase = (dstRow + col) * 4
                            if tileLinear.pixels[sBase + 3] > 0.5 {
                                outputRGBA16[dBase + 0] = PanoramaLinearImage.linearToSRGBUInt16(tileLinear.pixels[sBase + 0])
                                outputRGBA16[dBase + 1] = PanoramaLinearImage.linearToSRGBUInt16(tileLinear.pixels[sBase + 1])
                                outputRGBA16[dBase + 2] = PanoramaLinearImage.linearToSRGBUInt16(tileLinear.pixels[sBase + 2])
                                outputRGBA16[dBase + 3] = 65535
                                coverageMask[dstRow + col] = 1
                            }
                        }
                    }
                }

                doneTiles += 1
                onTileProgress(Double(doneTiles) / Double(totalTiles))
            }
        }

        linearCache.removeAll()
        lru.removeAll()

        return PanoramaRenderedOutput(
            rgba16: outputRGBA16,
            coverageMask: coverageMask,
            width: outW,
            height: outH
        )
    }

    private static func blendSingleTileCPU(
        padX0: Int,
        padY0: Int,
        padW: Int,
        padH: Int,
        loadedFrames: [(PanoramaFrameGeometry, PanoramaLinearImage)],
        layout: PanoramaCanvasLayout,
        seamMap: PanoramaSeamMap
    ) throws -> PanoramaLinearImage {
        let minDim = min(padW, padH)
        var levels = 1
        var d = minDim
        while levels < 6 && d >= 16 {
            d /= 2
            levels += 1
        }

        var levelSizes: [(Int, Int)] = []
        var lw = padW
        var lh = padH
        for _ in 0..<levels {
            levelSizes.append((lw, lh))
            lw = max(1, (lw + 1) / 2)
            lh = max(1, (lh + 1) / 2)
        }

        var accumColor = levelSizes.map { PanoramaLinearImage(width: $0.0, height: $0.1) }
        var accumWeight = levelSizes.map { [Float](repeating: 0, count: $0.0 * $0.1) }
        let vignette = layout.vignette

        for (frame, src) in loadedFrames {
            try Task.checkCancellation()
            let scaleX = Double(src.width) / Double(max(1, frame.sourceWidth))
            let scaleY = Double(src.height) / Double(max(1, frame.sourceHeight))
            let gain = frame.linearGain
            let halfW = Double(frame.sourceWidth) * 0.5
            let halfH = Double(frame.sourceHeight) * 0.5
            let invHalfDiagSq = 1.0 / max(1.0, halfW * halfW + halfH * halfH)

            // 1. Catmull-Rom warp frame into level-0 linear tile + smooth bilinear seam weight mask.
            var gColor = [PanoramaLinearImage(width: padW, height: padH)]
            var gWeight = [[Float](repeating: 0, count: padW * padH)]

            let seamScaleX = Double(seamMap.width) / Double(max(1, layout.canvasWidth))
            let seamScaleY = Double(seamMap.height) / Double(max(1, layout.canvasHeight))
            let targetIdx = Int32(frame.index)

            for y in 0..<padH {
                let canvasY = Double(padY0 + y) + 0.5
                let fy = canvasY * seamScaleY - 0.5
                let sy0 = max(0, min(seamMap.height - 1, Int(floor(fy))))
                let sy1 = min(sy0 + 1, seamMap.height - 1)
                let ty = Float(max(0.0, min(1.0, fy - Double(sy0))))
                let rowOff = y * padW

                for x in 0..<padW {
                    let canvasX = Double(padX0 + x) + 0.5
                    guard let srcPt = PanoramaProjectionSolver.inverseProjectToSource(
                        canvasX: canvasX, canvasY: canvasY, frame: frame, layout: layout
                    ) else { continue }
                    let s = src.sampleCatmullRom(x: srcPt.x * scaleX - 0.5, y: srcPt.y * scaleY - 0.5)
                    guard s.w > 0.5 else { continue }

                    let rdx = srcPt.x - halfW
                    let rdy = srcPt.y - halfH
                    let r2 = Float(min(1.0, max(0.0, (rdx * rdx + rdy * rdy) * invHalfDiagSq)))
                    let invV = vignette.inverseGain(rSquared: r2)

                    let pBase = (rowOff + x) * 4
                    gColor[0].pixels[pBase + 0] = max(0, s.x * gain.x * invV)
                    gColor[0].pixels[pBase + 1] = max(0, s.y * gain.y * invV)
                    gColor[0].pixels[pBase + 2] = max(0, s.z * gain.z * invV)
                    gColor[0].pixels[pBase + 3] = 1.0

                    // Smooth bilinear seam-weight lookup matching `panoBuildSeamWeight`.
                    let fx = canvasX * seamScaleX - 0.5
                    let sx0 = max(0, min(seamMap.width - 1, Int(floor(fx))))
                    let sx1 = min(sx0 + 1, seamMap.width - 1)
                    let tx = Float(max(0.0, min(1.0, fx - Double(sx0))))

                    let o00 = seamMap.owners[sy0 * seamMap.width + sx0]
                    let o10 = seamMap.owners[sy0 * seamMap.width + sx1]
                    let o01 = seamMap.owners[sy1 * seamMap.width + sx0]
                    let o11 = seamMap.owners[sy1 * seamMap.width + sx1]

                    let w00: Float = (o00 == targetIdx) ? 1.0 : (o00 < 0 ? 0.05 : 0.0)
                    let w10: Float = (o10 == targetIdx) ? 1.0 : (o10 < 0 ? 0.05 : 0.0)
                    let w01: Float = (o01 == targetIdx) ? 1.0 : (o01 < 0 ? 0.05 : 0.0)
                    let w11: Float = (o11 == targetIdx) ? 1.0 : (o11 < 0 ? 0.05 : 0.0)

                    let topW = w00 + (w10 - w00) * tx
                    let botW = w01 + (w11 - w01) * tx
                    gWeight[0][rowOff + x] = topW + (botW - topW) * ty
                }
            }

            // 2. Build mask-normalized Gaussian pyramids for color and weight (5x5 REDUCE).
            for l in 1..<levels {
                let (w, h) = levelSizes[l]
                gColor.append(downsampleColorCPU(gColor[l - 1], dstW: w, dstH: h))
                gWeight.append(downsampleWeightCPU(gWeight[l - 1], srcW: levelSizes[l - 1].0, srcH: levelSizes[l - 1].1, dstW: w, dstH: h))
            }

            // 3. Compute Laplacian bands using Burt-Adelson 5x5 EXPAND and accumulate.
            for l in 0..<levels {
                let (w, h) = levelSizes[l]
                let band: PanoramaLinearImage
                if l == levels - 1 {
                    band = gColor[l]
                } else {
                    band = subtractExpandedCPU(fine: gColor[l], coarse: gColor[l + 1])
                }

                let weightArr = gWeight[l]
                let pxCount = w * h
                for i in 0..<pxCount {
                    let b = i * 4
                    if band.pixels[b + 3] > 0.5 {
                        let effW = max(weightArr[i], 1e-4)
                        accumColor[l].pixels[b + 0] += band.pixels[b + 0] * effW
                        accumColor[l].pixels[b + 1] += band.pixels[b + 1] * effW
                        accumColor[l].pixels[b + 2] += band.pixels[b + 2] * effW
                        accumColor[l].pixels[b + 3] = 1.0
                        accumWeight[l][i] += effW
                    }
                }
            }
        }

        // 4. Normalize accumulated bands.
        for l in 0..<levels {
            let (w, h) = levelSizes[l]
            let pxCount = w * h
            for i in 0..<pxCount {
                let wSum = accumWeight[l][i]
                let b = i * 4
                if wSum > 1e-5 {
                    let invW = 1.0 / wSum
                    accumColor[l].pixels[b + 0] *= invW
                    accumColor[l].pixels[b + 1] *= invW
                    accumColor[l].pixels[b + 2] *= invW
                    accumColor[l].pixels[b + 3] = 1.0
                } else {
                    accumColor[l].pixels[b + 0] = 0
                    accumColor[l].pixels[b + 1] = 0
                    accumColor[l].pixels[b + 2] = 0
                    accumColor[l].pixels[b + 3] = 0
                }
            }
        }

        // 5. Collapse coarsest-to-finest using Burt-Adelson 5x5 EXPAND.
        for l in stride(from: levels - 2, through: 0, by: -1) {
            accumColor[l] = addExpandedCPU(fine: accumColor[l], coarse: accumColor[l + 1])
        }
        return accumColor[0]
    }

    private static func downsampleColorCPU(_ src: PanoramaLinearImage, dstW: Int, dstH: Int) -> PanoramaLinearImage {
        var dst = PanoramaLinearImage(width: dstW, height: dstH)
        let kernel: [Float] = [1, 4, 6, 4, 1]
        for y in 0..<dstH {
            let cy = y * 2
            for x in 0..<dstW {
                let cx = x * 2
                var r: Float = 0
                var g: Float = 0
                var b: Float = 0
                var sumW: Float = 0
                for dy in -2...2 {
                    let yy = max(0, min(src.height - 1, cy + dy))
                    let wy = kernel[dy + 2]
                    let row = yy * src.width
                    for dx in -2...2 {
                        let xx = max(0, min(src.width - 1, cx + dx))
                        let idx = (row + xx) * 4
                        if src.pixels[idx + 3] > 0.5 {
                            let w = wy * kernel[dx + 2]
                            r += src.pixels[idx + 0] * w
                            g += src.pixels[idx + 1] * w
                            b += src.pixels[idx + 2] * w
                            sumW += w
                        }
                    }
                }
                let outIdx = (y * dstW + x) * 4
                if sumW > 1e-4 {
                    let inv = 1.0 / sumW
                    dst.pixels[outIdx + 0] = r * inv
                    dst.pixels[outIdx + 1] = g * inv
                    dst.pixels[outIdx + 2] = b * inv
                    dst.pixels[outIdx + 3] = 1.0
                }
            }
        }
        return dst
    }

    private static func downsampleWeightCPU(
        _ src: [Float],
        srcW: Int,
        srcH: Int,
        dstW: Int,
        dstH: Int
    ) -> [Float] {
        var dst = [Float](repeating: 0, count: dstW * dstH)
        let kernel: [Float] = [1, 4, 6, 4, 1]
        for y in 0..<dstH {
            let cy = y * 2
            for x in 0..<dstW {
                let cx = x * 2
                var sumV: Float = 0
                var sumK: Float = 0
                for dy in -2...2 {
                    let yy = max(0, min(srcH - 1, cy + dy))
                    let wy = kernel[dy + 2]
                    let row = yy * srcW
                    for dx in -2...2 {
                        let xx = max(0, min(srcW - 1, cx + dx))
                        let w = wy * kernel[dx + 2]
                        sumV += src[row + xx] * w
                        sumK += w
                    }
                }
                dst[y * dstW + x] = sumV / max(sumK, 1e-4)
            }
        }
        return dst
    }

    /// Separable mask-normalized Burt-Adelson 5x5 EXPAND operator matching `expandBurtAdelson5x5` in MSL.
    @inline(__always)
    private static func expandBurtAdelson5x5CPU(
        coarse: PanoramaLinearImage,
        gx: Int,
        gy: Int
    ) -> SIMD4<Float> {
        let cw = coarse.width
        let ch = coarse.height
        let evenX = (gx & 1) == 0
        let evenY = (gy & 1) == 0
        let cxBase = evenX ? ((gx >> 1) - 1) : (gx >> 1)
        let cyBase = evenY ? ((gy >> 1) - 1) : (gy >> 1)
        let countX = evenX ? 3 : 2
        let countY = evenY ? 3 : 2

        let wx0: Float = evenX ? 0.125 : 0.5
        let wx1: Float = evenX ? 0.750 : 0.5
        let wx2: Float = 0.125

        let wy0: Float = evenY ? 0.125 : 0.5
        let wy1: Float = evenY ? 0.750 : 0.5
        let wy2: Float = 0.125

        var sumR: Float = 0
        var sumG: Float = 0
        var sumB: Float = 0
        var sumW: Float = 0

        for j in 0..<countY {
            let yy = max(0, min(ch - 1, cyBase + j))
            let wyj = (j == 0) ? wy0 : ((j == 1) ? wy1 : wy2)
            let row = yy * cw
            for i in 0..<countX {
                let xx = max(0, min(cw - 1, cxBase + i))
                let idx = (row + xx) * 4
                if coarse.pixels[idx + 3] > 0.5 {
                    let wxi = (i == 0) ? wx0 : ((i == 1) ? wx1 : wx2)
                    let w = wyj * wxi
                    sumR += coarse.pixels[idx + 0] * w
                    sumG += coarse.pixels[idx + 1] * w
                    sumB += coarse.pixels[idx + 2] * w
                    sumW += w
                }
            }
        }

        if sumW > 1e-4 {
            let inv = 1.0 / sumW
            return SIMD4<Float>(sumR * inv, sumG * inv, sumB * inv, 1.0)
        }
        return SIMD4<Float>(0, 0, 0, 0)
    }

    private static func subtractExpandedCPU(
        fine: PanoramaLinearImage,
        coarse: PanoramaLinearImage
    ) -> PanoramaLinearImage {
        var out = PanoramaLinearImage(width: fine.width, height: fine.height)
        for y in 0..<fine.height {
            let row = y * fine.width
            for x in 0..<fine.width {
                let idx = (row + x) * 4
                guard fine.pixels[idx + 3] > 0.5 else { continue }
                let up = expandBurtAdelson5x5CPU(coarse: coarse, gx: x, gy: y)
                let baseR = (up.w > 0.5) ? up.x : fine.pixels[idx + 0]
                let baseG = (up.w > 0.5) ? up.y : fine.pixels[idx + 1]
                let baseB = (up.w > 0.5) ? up.z : fine.pixels[idx + 2]
                out.pixels[idx + 0] = fine.pixels[idx + 0] - baseR
                out.pixels[idx + 1] = fine.pixels[idx + 1] - baseG
                out.pixels[idx + 2] = fine.pixels[idx + 2] - baseB
                out.pixels[idx + 3] = 1.0
            }
        }
        return out
    }

    private static func addExpandedCPU(
        fine: PanoramaLinearImage,
        coarse: PanoramaLinearImage
    ) -> PanoramaLinearImage {
        var out = PanoramaLinearImage(width: fine.width, height: fine.height)
        for y in 0..<fine.height {
            let row = y * fine.width
            for x in 0..<fine.width {
                let idx = (row + x) * 4
                guard fine.pixels[idx + 3] > 0.5 else { continue }
                let up = expandBurtAdelson5x5CPU(coarse: coarse, gx: x, gy: y)
                let addR = (up.w > 0.5) ? up.x : 0.0
                let addG = (up.w > 0.5) ? up.y : 0.0
                let addB = (up.w > 0.5) ? up.z : 0.0
                out.pixels[idx + 0] = fine.pixels[idx + 0] + addR
                out.pixels[idx + 1] = fine.pixels[idx + 1] + addG
                out.pixels[idx + 2] = fine.pixels[idx + 2] + addB
                out.pixels[idx + 3] = 1.0
            }
        }
        return out
    }
}
