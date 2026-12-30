import Accelerate
import CoreGraphics
import Foundation
import Metal
import simd

/// Rendered tiled panorama pixel output prior to optional auto-crop and `CGImage` wrapping.
internal struct PanoramaRenderedOutput: Sendable {
    /// Display P3 RGBA8 pixel data (`width * height * 4` bytes, premultipliedLast).
    let rgba8: [UInt8]
    /// Exact binary pixel coverage mask (`width * height` bytes; `1` = covered, `0` = warp border).
    let coverageMask: [UInt8]
    let width: Int
    let height: Int
}

/// GPU-accelerated Apple Silicon Metal tiled panorama warper and multi-band Laplacian pyramid blender.
///
/// Renders arbitrary-width panoramas (including `> 16384` px wide sweeps) in bounded overlapping
/// tiles (`2048 × 2048` inner + `64` px halo) so peak GPU texture allocations stay safely below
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

    /// Inner tile edge size in pixels (padded by `tilePadding` on each side for seamless pyramid blending).
    private let innerTileSize: Int = 2048
    /// Pyramid overlap halo in pixels on each side of a tile (`2^5 = 32`, `64` px covers 5-6 levels cleanly).
    private let tilePadding: Int = 64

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
        self.linearToDisplayPipeline = try makePipeline("panoLinearToDisplayRGBA8")
    }

    /// Warps and multi-band blends all source frames into a full-resolution tiled Display P3 output buffer.
    ///
    /// Args:
    ///   images: Full-resolution decoded source `CGImage` frames.
    ///   layout: Resolved panorama canvas layout with gains populated.
    ///   seamMap: Global minimum-energy seam ownership map.
    ///   onTileProgress: Optional progress callback `[0, 1]` emitted after each completed tile.
    ///
    /// Returns:
    ///   A `PanoramaRenderedOutput` containing Display P3 RGBA8 pixels and exact coverage mask.
    ///
    /// Throws:
    ///   `CancellationError` or `PanoramaError.renderFailed`.
    func render(
        images: [CGImage],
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

        // Lazily upload source frames as needed, capping simultaneous uploaded textures to preserve RAM.
        var uploadedFrames: [Int: MTLTexture] = [:]
        let maxCachedSourceTextures = 8
        var uploadLRU: [Int] = []

        func sourceTexture(for index: Int) throws -> MTLTexture {
            if let cached = uploadedFrames[index] {
                if let pos = uploadLRU.firstIndex(of: index) {
                    uploadLRU.remove(at: pos)
                }
                uploadLRU.append(index)
                return cached
            }
            while uploadLRU.count >= maxCachedSourceTextures {
                let oldest = uploadLRU.removeFirst()
                uploadedFrames.removeValue(forKey: oldest)
            }
            let tex = try uploadCGImageAsRGBA8Texture(images[index])
            uploadedFrames[index] = tex
            uploadLRU.append(index)
            return tex
        }

        var outputRGBA = [UInt8](repeating: 0, count: outW * outH * 4)
        var coverageMask = [UInt8](repeating: 0, count: outW * outH)

        let tilesX = max(1, (outW + innerTileSize - 1) / innerTileSize)
        let tilesY = max(1, (outH + innerTileSize - 1) / innerTileSize)
        let totalTiles = tilesX * tilesY
        var completedTiles = 0

        for ty in 0..<tilesY {
            for tx in 0..<tilesX {
                try Task.checkCancellation()

                let innerX0 = tx * innerTileSize
                let innerY0 = ty * innerTileSize
                let innerW = min(innerTileSize, outW - innerX0)
                let innerH = min(innerTileSize, outH - innerY0)

                let padX0 = max(0, innerX0 - tilePadding)
                let padY0 = max(0, innerY0 - tilePadding)
                let padX1 = min(outW, innerX0 + innerW + tilePadding)
                let padY1 = min(outH, innerY0 + innerH + tilePadding)
                let padW = padX1 - padX0
                let padH = padY1 - padY0

                let paddedTileRect = CGRect(x: padX0, y: padY0, width: padW, height: padH)
                let intersectingFrames = layout.frames.filter { $0.canvasBounds.intersects(paddedTileRect) }

                if !intersectingFrames.isEmpty {
                    let tileBytes = try await renderSingleTile(
                        padX0: padX0,
                        padY0: padY0,
                        padW: padW,
                        padH: padH,
                        intersectingFrames: intersectingFrames,
                        layout: layout,
                        seamMap: seamMap,
                        seamTex: seamTex,
                        sourceTextureProvider: sourceTexture
                    )

                    // Copy unpadded inner region into final output buffer and exact coverage mask.
                    let localOffsetX = innerX0 - padX0
                    let localOffsetY = innerY0 - padY0
                    tileBytes.withUnsafeBufferPointer { srcPtr in
                        outputRGBA.withUnsafeMutableBufferPointer { dstPtr in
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
                                        dstPtr[d + 3] = alpha > 0 ? 255 : 0
                                        covPtr[covRowStart + col] = alpha > 127 ? 1 : 0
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

        return PanoramaRenderedOutput(
            rgba8: outputRGBA,
            coverageMask: coverageMask,
            width: outW,
            height: outH
        )
    }

    private func renderSingleTile(
        padX0: Int,
        padY0: Int,
        padW: Int,
        padH: Int,
        intersectingFrames: [PanoramaFrameGeometry],
        layout: PanoramaCanvasLayout,
        seamMap: PanoramaSeamMap,
        seamTex: MTLTexture,
        sourceTextureProvider: (Int) throws -> MTLTexture
    ) async throws -> [UInt8] {
        // Determine pyramid depth (up to 5 levels while keeping coarsest >= 8 px).
        let minDim = min(padW, padH)
        var levels = 1
        var d = minDim
        while levels < 5 && d >= 16 {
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

        // Allocate per-tile pyramid working textures (private GPU memory) + ping-pong accumulators.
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

        // Shared readback texture for final gamma-encoded Display P3 RGBA8 tile.
        let outDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: padW,
            height: padH,
            mipmapped: false
        )
        outDesc.usage = [.shaderWrite, .shaderRead]
        outDesc.storageMode = .shared
        guard let outputTileTex = device.makeTexture(descriptor: outDesc) else {
            throw PanoramaError.renderFailed("Unable to allocate shared output tile texture.")
        }

        // Pre-fetch source textures for all frames intersecting this tile.
        var frameTextures: [(PanoramaFrameGeometry, MTLTexture)] = []
        frameTextures.reserveCapacity(intersectingFrames.count)
        for frame in intersectingFrames {
            frameTextures.append((frame, try sourceTextureProvider(frame.index)))
        }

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

        // 2. Stream each intersecting frame: warp -> seam weight -> build pyramids -> accumulate into ping-pong buffers.
        let projCode = PanoramaProjectionCode(resolved: layout.resolvedProjection).rawValue
        let cosH = Float(cos(layout.horizonRadians))
        let sinH = Float(sin(layout.horizonRadians))
        var pingPong = false // false: read A, write B; true: read B, write A

        for (frame, srcTex) in frameTextures {
            let invH = frame.inverseHomography
            var warpU = PanoramaWarpUniforms(
                invHCol0: SIMD4<Float>(Float(invH.columns.0.x), Float(invH.columns.0.y), Float(invH.columns.0.z), 0),
                invHCol1: SIMD4<Float>(Float(invH.columns.1.x), Float(invH.columns.1.y), Float(invH.columns.1.z), 0),
                invHCol2: SIMD4<Float>(Float(invH.columns.2.x), Float(invH.columns.2.y), Float(invH.columns.2.z), 0),
                gainAndScale: SIMD4<Float>(frame.linearGain.x, frame.linearGain.y, frame.linearGain.z, Float(frame.frameScale)),
                projParams: SIMD4<Float>(
                    Float(frame.projectedOffsetX),
                    Float(frame.projectedOffsetY),
                    Float(layout.focalLengthPixels),
                    Float(cos(frame.localRollRadians))
                ),
                rollAndHorizon: SIMD4<Float>(Float(sin(frame.localRollRadians)), cosH, sinH, 0),
                canvasCenters: SIMD4<Float>(
                    Float(layout.canvasCenterX),
                    Float(layout.canvasCenterY),
                    Float(layout.unrotatedCenterX),
                    Float(layout.unrotatedCenterY)
                ),
                tileAndSrc: SIMD4<Int32>(Int32(padX0), Int32(padY0), Int32(frame.sourceWidth), Int32(frame.sourceHeight)),
                modeAndFlags: SIMD4<Int32>(projCode, Int32(padW), Int32(padH), 0)
            )

            // Warp source frame into level-0 linear RGBA16Float texture.
            encodeDispatch(encoder, pipeline: warpPipeline, width: padW, height: padH) { enc in
                enc.setTexture(srcTex, index: 0)
                enc.setTexture(frameGaussColor[0], index: 1)
                enc.setBytes(&warpU, length: MemoryLayout<PanoramaWarpUniforms>.stride, index: 0)
            }

            // Build level-0 seam weight from global seam ownership texture.
            var seamU = PanoramaSeamMaskUniforms(
                tileOriginAndSize: SIMD4<Int32>(Int32(padX0), Int32(padY0), Int32(padW), Int32(padH)),
                seamSizeAndFrame: SIMD4<Int32>(Int32(seamMap.width), Int32(seamMap.height), Int32(frame.index), 0),
                canvasToSeamScale: SIMD4<Float>(seamMap.canvasToSeamScaleX, seamMap.canvasToSeamScaleY, 0, 0)
            )
            encodeDispatch(encoder, pipeline: seamWeightPipeline, width: padW, height: padH) { enc in
                enc.setTexture(frameGaussColor[0], index: 0)
                enc.setTexture(seamTex, index: 1)
                enc.setTexture(frameGaussWeight[0], index: 2)
                enc.setBytes(&seamU, length: MemoryLayout<PanoramaSeamMaskUniforms>.stride, index: 0)
            }

            // Downsample color & seam weight Gaussian pyramids.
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

            // Compute Laplacian bands L[l] = G[l] - upsample(G[l+1]).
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

        // 3. Normalize accumulated pyramid bands into `frameLapBand` (reusing buffers cleanly).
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

        // 4. Collapse coarsest-to-finest pyramid into `frameGaussColor[0]`.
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

        // 5. Convert final reconstructed linear tile to Display P3 RGBA8.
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

        var bytes = [UInt8](repeating: 0, count: padW * padH * 4)
        bytes.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            outputTileTex.getBytes(
                base,
                bytesPerRow: padW * 4,
                from: MTLRegionMake2D(0, 0, padW, padH),
                mipmapLevel: 0
            )
        }
        return bytes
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

    private func uploadCGImageAsRGBA8Texture(_ cgImage: CGImage) throws -> MTLTexture {
        let w = cgImage.width
        let h = cgImage.height
        let colorSpace = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        let ok: Bool = rgba.withUnsafeMutableBytes { buf in
            guard let base = buf.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: w,
                      height: h,
                      bitsPerComponent: 8,
                      bytesPerRow: w * 4,
                      space: colorSpace,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
                  ) else {
                return false
            }
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else {
            throw PanoramaError.renderFailed("Unable to rasterize source frame for Metal upload.")
        }

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: w,
            height: h,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: desc) else {
            throw PanoramaError.renderFailed("Unable to allocate Metal source texture (\(w) × \(h)).")
        }
        rgba.withUnsafeBytes { buf in
            guard let base = buf.baseAddress else { return }
            tex.replace(
                region: MTLRegionMake2D(0, 0, w, h),
                mipmapLevel: 0,
                withBytes: base,
                bytesPerRow: w * 4
            )
        }
        return tex
    }
}

/// Pure CPU (`Accelerate` / CoreGraphics) tiled panorama warper and multi-band Burt–Adelson
/// Laplacian pyramid blender used automatically when `MTLCreateSystemDefaultDevice() == nil`
/// (e.g., headless CI environments).
internal enum CPUPanoramaTileBlender {
    private static let innerTileSize: Int = 1024
    private static let tilePadding: Int = 48

    /// Warps and multi-band blends all source frames on CPU with identical projection, seam, and gain math.
    ///
    /// Args:
    ///   images: Full-resolution decoded source `CGImage` frames.
    ///   layout: Resolved panorama canvas layout with gains populated.
    ///   seamMap: Global minimum-energy seam ownership map.
    ///   onTileProgress: Optional progress callback `[0, 1]` emitted after each completed tile.
    ///
    /// Returns:
    ///   A `PanoramaRenderedOutput` containing Display P3 RGBA8 pixels and exact coverage mask.
    ///
    /// Throws:
    ///   `CancellationError` or `PanoramaError.renderFailed`.
    static func render(
        images: [CGImage],
        layout: PanoramaCanvasLayout,
        seamMap: PanoramaSeamMap,
        onTileProgress: (Double) -> Void = { _ in }
    ) throws -> PanoramaRenderedOutput {
        try Task.checkCancellation()
        let outW = layout.canvasWidth
        let outH = layout.canvasHeight
        guard outW > 0, outH > 0 else {
            throw PanoramaError.invalidCanvasBounds(width: outW, height: outH)
        }

        // Decode source linear images lazily with a small bounded cache to keep memory low.
        var linearCache: [Int: PanoramaLinearImage] = [:]
        var lru: [Int] = []
        let maxCached = 6

        func linearFrame(_ idx: Int) throws -> PanoramaLinearImage {
            if let existing = linearCache[idx] {
                if let p = lru.firstIndex(of: idx) { lru.remove(at: p) }
                lru.append(idx)
                return existing
            }
            while lru.count >= maxCached {
                let oldest = lru.removeFirst()
                linearCache.removeValue(forKey: oldest)
            }
            guard let img = PanoramaLinearImage.from(cgImage: images[idx]) else {
                throw PanoramaError.renderFailed("CPU fallback failed to decode frame \(idx).")
            }
            linearCache[idx] = img
            lru.append(idx)
            return img
        }

        var outputRGBA = [UInt8](repeating: 0, count: outW * outH * 4)
        var coverageMask = [UInt8](repeating: 0, count: outW * outH)

        let tilesX = max(1, (outW + innerTileSize - 1) / innerTileSize)
        let tilesY = max(1, (outH + innerTileSize - 1) / innerTileSize)
        let totalTiles = tilesX * tilesY
        var doneTiles = 0

        for ty in 0..<tilesY {
            for tx in 0..<tilesX {
                try Task.checkCancellation()

                let innerX0 = tx * innerTileSize
                let innerY0 = ty * innerTileSize
                let innerW = min(innerTileSize, outW - innerX0)
                let innerH = min(innerTileSize, outH - innerY0)

                let padX0 = max(0, innerX0 - tilePadding)
                let padY0 = max(0, innerY0 - tilePadding)
                let padX1 = min(outW, innerX0 + innerW + tilePadding)
                let padY1 = min(outH, innerY0 + innerH + tilePadding)
                let padW = padX1 - padX0
                let padH = padY1 - padY0

                let tileRect = CGRect(x: padX0, y: padY0, width: padW, height: padH)
                let activeFrames = layout.frames.filter { $0.canvasBounds.intersects(tileRect) }

                if !activeFrames.isEmpty {
                    let tileLinear = try blendSingleTileCPU(
                        padX0: padX0,
                        padY0: padY0,
                        padW: padW,
                        padH: padH,
                        activeFrames: activeFrames,
                        layout: layout,
                        seamMap: seamMap,
                        linearFrameProvider: linearFrame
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
                                outputRGBA[dBase + 0] = PanoramaLinearImage.linearToSRGBByte(tileLinear.pixels[sBase + 0])
                                outputRGBA[dBase + 1] = PanoramaLinearImage.linearToSRGBByte(tileLinear.pixels[sBase + 1])
                                outputRGBA[dBase + 2] = PanoramaLinearImage.linearToSRGBByte(tileLinear.pixels[sBase + 2])
                                outputRGBA[dBase + 3] = 255
                                coverageMask[dstRow + col] = 1
                            }
                        }
                    }
                }

                doneTiles += 1
                onTileProgress(Double(doneTiles) / Double(totalTiles))
            }
        }

        return PanoramaRenderedOutput(
            rgba8: outputRGBA,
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
        activeFrames: [PanoramaFrameGeometry],
        layout: PanoramaCanvasLayout,
        seamMap: PanoramaSeamMap,
        linearFrameProvider: (Int) throws -> PanoramaLinearImage
    ) throws -> PanoramaLinearImage {
        let minDim = min(padW, padH)
        var levels = 1
        var d = minDim
        while levels < 5 && d >= 16 {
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

        for frame in activeFrames {
            try Task.checkCancellation()
            let src = try linearFrameProvider(frame.index)
            let gain = frame.linearGain

            // 1. Warp frame into level-0 linear tile + seam weight mask.
            var gColor = [PanoramaLinearImage(width: padW, height: padH)]
            var gWeight = [[Float](repeating: 0, count: padW * padH)]

            for y in 0..<padH {
                let canvasY = Double(padY0 + y) + 0.5
                let sySeam = max(0, min(seamMap.height - 1, Int(floor(canvasY * Double(seamMap.canvasToSeamScaleY)))))
                let rowOff = y * padW
                for x in 0..<padW {
                    let canvasX = Double(padX0 + x) + 0.5
                    guard let srcPt = PanoramaProjectionSolver.inverseProjectToSource(
                        canvasX: canvasX, canvasY: canvasY, frame: frame, layout: layout
                    ) else { continue }
                    let s = src.sampleBilinear(x: srcPt.x, y: srcPt.y)
                    guard s.w > 0.5 else { continue }

                    let pBase = (rowOff + x) * 4
                    gColor[0].pixels[pBase + 0] = max(0, s.x * gain.x)
                    gColor[0].pixels[pBase + 1] = max(0, s.y * gain.y)
                    gColor[0].pixels[pBase + 2] = max(0, s.z * gain.z)
                    gColor[0].pixels[pBase + 3] = 1.0

                    let sxSeam = max(0, min(seamMap.width - 1, Int(floor(canvasX * Double(seamMap.canvasToSeamScaleX)))))
                    let owner = seamMap.owners[sySeam * seamMap.width + sxSeam]
                    gWeight[0][rowOff + x] = (owner == Int32(frame.index)) ? 1.0 : (owner < 0 ? 0.05 : 0.0)
                }
            }

            // 2. Build mask-normalized Gaussian pyramids for color and weight.
            for l in 1..<levels {
                let (w, h) = levelSizes[l]
                gColor.append(downsampleColorCPU(gColor[l - 1], dstW: w, dstH: h))
                gWeight.append(downsampleWeightCPU(gWeight[l - 1], srcW: levelSizes[l - 1].0, srcH: levelSizes[l - 1].1, dstW: w, dstH: h))
            }

            // 3. Compute Laplacian bands and accumulate.
            for l in 0..<levels {
                let (w, h) = levelSizes[l]
                let band: PanoramaLinearImage
                if l == levels - 1 {
                    band = gColor[l]
                } else {
                    band = subtractUpsampledCPU(fine: gColor[l], coarse: gColor[l + 1])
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

        // 5. Collapse coarsest-to-finest.
        for l in stride(from: levels - 2, through: 0, by: -1) {
            accumColor[l] = addUpsampledCPU(fine: accumColor[l], coarse: accumColor[l + 1])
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

    private static func subtractUpsampledCPU(
        fine: PanoramaLinearImage,
        coarse: PanoramaLinearImage
    ) -> PanoramaLinearImage {
        var out = PanoramaLinearImage(width: fine.width, height: fine.height)
        let scaleX = Double(coarse.width) / Double(max(fine.width, 1))
        let scaleY = Double(coarse.height) / Double(max(fine.height, 1))
        for y in 0..<fine.height {
            let cy = (Double(y) + 0.5) * scaleY - 0.5
            let row = y * fine.width
            for x in 0..<fine.width {
                let idx = (row + x) * 4
                guard fine.pixels[idx + 3] > 0.5 else { continue }
                let cx = (Double(x) + 0.5) * scaleX - 0.5
                let up = sampleBilinearClamped(coarse, x: cx, y: cy)
                let baseR: Float
                let baseG: Float
                let baseB: Float
                if up.w > 1e-3 {
                    let invA = up.w >= 0.999 ? 1.0 : (1.0 / up.w)
                    baseR = up.x * invA
                    baseG = up.y * invA
                    baseB = up.z * invA
                } else {
                    baseR = fine.pixels[idx + 0]
                    baseG = fine.pixels[idx + 1]
                    baseB = fine.pixels[idx + 2]
                }
                out.pixels[idx + 0] = fine.pixels[idx + 0] - baseR
                out.pixels[idx + 1] = fine.pixels[idx + 1] - baseG
                out.pixels[idx + 2] = fine.pixels[idx + 2] - baseB
                out.pixels[idx + 3] = 1.0
            }
        }
        return out
    }

    private static func addUpsampledCPU(
        fine: PanoramaLinearImage,
        coarse: PanoramaLinearImage
    ) -> PanoramaLinearImage {
        var out = PanoramaLinearImage(width: fine.width, height: fine.height)
        let scaleX = Double(coarse.width) / Double(max(fine.width, 1))
        let scaleY = Double(coarse.height) / Double(max(fine.height, 1))
        for y in 0..<fine.height {
            let cy = (Double(y) + 0.5) * scaleY - 0.5
            let row = y * fine.width
            for x in 0..<fine.width {
                let idx = (row + x) * 4
                guard fine.pixels[idx + 3] > 0.5 else { continue }
                let cx = (Double(x) + 0.5) * scaleX - 0.5
                let up = sampleBilinearClamped(coarse, x: cx, y: cy)
                var addR: Float = 0
                var addG: Float = 0
                var addB: Float = 0
                if up.w > 1e-3 {
                    let invA = up.w >= 0.999 ? 1.0 : (1.0 / up.w)
                    addR = up.x * invA
                    addG = up.y * invA
                    addB = up.z * invA
                }
                out.pixels[idx + 0] = fine.pixels[idx + 0] + addR
                out.pixels[idx + 1] = fine.pixels[idx + 1] + addG
                out.pixels[idx + 2] = fine.pixels[idx + 2] + addB
                out.pixels[idx + 3] = 1.0
            }
        }
        return out
    }

    @inline(__always)
    private static func sampleBilinearClamped(_ img: PanoramaLinearImage, x: Double, y: Double) -> SIMD4<Float> {
        let cx = max(0.0, min(Double(img.width - 1), x))
        let cy = max(0.0, min(Double(img.height - 1), y))
        return img.sampleBilinear(x: cx, y: cy)
    }
}
