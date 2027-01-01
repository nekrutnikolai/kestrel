import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import KestrelCore
import Metal
import simd

/// Closure loading an orientation-corrected `CGImage` for a `PhotoAsset` at an optional
/// longest-edge working pixel cap (`nil` requests full native sensor resolution).
public typealias FocusStackSliceLoader = @Sendable (PhotoAsset, Int?) async throws -> CGImage

/// Errors raised by `MetalFocusStackService` during validation, decoding, alignment, or fusion.
public enum FocusStackError: Error, LocalizedError, Sendable {
    /// No active slices remain after filtering `request.excludedAssetIDs`.
    case insufficientSlices(activeCount: Int)
    /// A `.photoLibrary` asset was requested without supplying a `FocusStackSliceLoader` closure.
    case photoLibraryLoaderRequired(assetID: String)
    /// Decoding a focus-bracket slice failed.
    case imageDecodeFailed(assetID: String, reason: String)
    /// Metal compute pipeline compilation or GPU dispatch failed.
    case metalPipelineError(String)
    /// Encoding the fused master or coverage map into a `CGImage` failed.
    case outputEncodingFailed(String)

    public var errorDescription: String? {
        switch self {
        case let .insufficientSlices(activeCount):
            return "Focus stacking requires at least 1 active slice (found \(activeCount))."
        case let .photoLibraryLoaderRequired(assetID):
            return "A custom sliceLoader closure is required to decode Apple Photos asset '\(assetID)'."
        case let .imageDecodeFailed(assetID, reason):
            return "Failed to decode focus-stack slice '\(assetID)': \(reason)"
        case let .metalPipelineError(message):
            return "Metal focus-stack pipeline error: \(message)"
        case let .outputEncodingFailed(message):
            return "Failed to encode focus-stack output image: \(message)"
        }
    }
}

// MARK: - Metal Uniform Layouts (16-Byte Aligned, Matching FocusStackShaders.swift)

private struct WarpUniforms {
    var invTransform: simd_float3x3
    var rgbGain: SIMD3<Float>
    var dstSize: SIMD2<UInt32>
    var srcSize: SIMD2<UInt32>
    var isIdentity: UInt32
    var pad0: UInt32 = 0
    var pad1: SIMD2<UInt32> = .zero
}

private struct LevelSizeUniforms {
    var levelSize: SIMD2<UInt32>
    var coarseSize: SIMD2<UInt32>
    var flags: UInt32 = 0
    var pad0: UInt32 = 0
    var param0: Float = 0
    var pad1: Float = 0
}

private struct AccumulateUniforms {
    var levelSize: SIMD2<UInt32>
    var coarseSize: SIMD2<UInt32>
    var sliceIndex: UInt32
    var updateWinner: UInt32
    var isBaseLevel: UInt32
    var modeFlags: UInt32 = 0
    var weightPower: Float
    var energyEpsilon: Float
    var noiseFloor: Float
    var pad0: Float = 0
}

private struct CoverageUniforms {
    var dstSize: SIMD2<UInt32>
    var srcSize: SIMD2<UInt32>
    var sliceCount: UInt32
    var pad: UInt32 = 0
}

// MARK: - Compiled Metal Compute Pipeline Bundle

private final class FocusStackMetalPipelines: @unchecked Sendable {
    let context: MetalContext
    let clearLevel: MTLComputePipelineState
    let clearWinners: MTLComputePipelineState
    let warpSlice: MTLComputePipelineState
    let downsample: MTLComputePipelineState
    let computeEnergy: MTLComputePipelineState
    let downsampleEnergy: MTLComputePipelineState
    let blurEnergyH: MTLComputePipelineState
    let blurEnergyV: MTLComputePipelineState
    let accumulateLevel: MTLComputePipelineState
    let collapseLevel: MTLComputePipelineState
    let finalize16Bit: MTLComputePipelineState
    let finalize8Bit: MTLComputePipelineState
    let makeProxy8Bit: MTLComputePipelineState
    let renderCoverageMap: MTLComputePipelineState

    init(context: MetalContext) throws {
        guard context.device.readWriteTextureSupport == .tier2 else {
            throw FocusStackError.metalPipelineError(
                "GPU does not support Tier 2 read-write textures required for streaming accumulation."
            )
        }

        let library: MTLLibrary
        do {
            library = try context.device.makeLibrary(source: FocusStackShaders.source, options: nil)
        } catch {
            throw FocusStackError.metalPipelineError("Shader compilation failed: \(error.localizedDescription)")
        }

        func makePipeline(_ name: String) throws -> MTLComputePipelineState {
            guard let fn = library.makeFunction(name: name) else {
                throw FocusStackError.metalPipelineError("Missing Metal kernel '\(name)'")
            }
            do {
                return try context.device.makeComputePipelineState(function: fn)
            } catch {
                throw FocusStackError.metalPipelineError("Failed creating pipeline '\(name)': \(error.localizedDescription)")
            }
        }

        self.context = context
        self.clearLevel = try makePipeline("focusStackClearLevel")
        self.clearWinners = try makePipeline("focusStackClearWinners")
        self.warpSlice = try makePipeline("focusStackWarpSlice")
        self.downsample = try makePipeline("focusStackDownsample")
        self.computeEnergy = try makePipeline("focusStackComputeEnergy")
        self.downsampleEnergy = try makePipeline("focusStackDownsampleEnergy")
        self.blurEnergyH = try makePipeline("focusStackBlurEnergyH")
        self.blurEnergyV = try makePipeline("focusStackBlurEnergyV")
        self.accumulateLevel = try makePipeline("focusStackAccumulateLevel")
        self.collapseLevel = try makePipeline("focusStackCollapseLevel")
        self.finalize16Bit = try makePipeline("focusStackFinalize16Bit")
        self.finalize8Bit = try makePipeline("focusStackFinalize8Bit")
        self.makeProxy8Bit = try makePipeline("focusStackMakeProxy8Bit")
        self.renderCoverageMap = try makePipeline("focusStackRenderCoverageMap")
    }
}

// MARK: - Apple Silicon Metal Focus Stacking Service

/// Phase 2 Apple Silicon Metal Focus Stacking Engine conforming to `FocusStackService`.
///
/// Implements ADR-003 memory-bounded streaming pyramid accumulation: slices are decoded,
/// aligned against their neighbor/anchor frame (correcting handheld translation, camera roll,
/// and lens focus-breathing scale magnification), and accumulated one at a time into running
/// GPU/Unified-Memory Laplacian pyramid buffers so peak memory stays well below `< 2.5 GB`
/// even for 20–40 full-sensor RAW slices on 16 GB Macs.
///
/// Automatically falls back to an equivalent Accelerate/CPU streaming Laplacian pyramid engine
/// when `MTLCreateSystemDefaultDevice() == nil` (e.g., headless CI).
public final class MetalFocusStackService: FocusStackService, @unchecked Sendable {
    /// Maximum pixel dimension (width or height) for CoreAnimation-safe 8-bit Display P3
    /// focus-stack Loupe previews (`3,072 px`, ~24 MB max).
    ///
    /// Keeping an 8-bit Display P3 preview within `3,072 px` guarantees smooth CoreAnimation
    /// layer presentation and allows `FocusStackResult.compactedForPreviewRetention()` to drop
    /// the heavy 16-bit full-resolution `fusedImage` after auto-saving to `"Kestrel Masters"`,
    /// following Apple Human Interface Guidelines
    /// (`https://developer.apple.com/design/human-interface-guidelines`).
    public static let maxDisplayPreviewDimension: Int = 3_072

    private static let maxDiagnosticOverlayDimension: Int = 4096

    private let providedMetalContext: MetalContext?
    private let rawDecoder: any RAWDecoder
    private let customSliceLoader: FocusStackSliceLoader?
    private let displayP3ColorSpace: CGColorSpace

    private let lock = NSLock()
    private var cachedPipelines: FocusStackMetalPipelines?
    private var cachedFallbackCIContext: CIContext?
    private var didAttemptMetalInit: Bool = false

    /// Creates an Apple Silicon Metal focus-stacking service.
    ///
    /// Note: Metal shader compilation is deferred lazily off `@MainActor` until the first
    /// `mergeFocusStack` call so app startup latency remains `< 100 ms`.
    ///
    /// Args:
    ///   metalContext: Optional shared `MetalContext`. When `nil`, one is lazily initialized on
    ///     first merge if a Metal GPU is available.
    ///   rawDecoder: Pluggable `RAWDecoder` used for local RAW/image files (defaults to `AppleRAWDecoder()`).
    ///   sliceLoader: Optional custom `@Sendable (PhotoAsset, Int?) async throws -> CGImage` loader
    ///     supporting `.photoLibrary` assets (via PhotoKit) or custom test fixtures. When `nil`,
    ///     local files are decoded via `rawDecoder`.
    public init(
        metalContext: MetalContext? = nil,
        rawDecoder: any RAWDecoder = AppleRAWDecoder(),
        sliceLoader: FocusStackSliceLoader? = nil
    ) {
        self.providedMetalContext = metalContext
        self.rawDecoder = rawDecoder
        self.customSliceLoader = sliceLoader
        self.displayP3ColorSpace = metalContext?.displayP3ColorSpace
            ?? CGColorSpace(name: CGColorSpace.displayP3)
            ?? CGColorSpaceCreateDeviceRGB()
    }

    /// Merges a focus-bracket stack into a single extended-depth-of-field Display P3 master,
    /// accompanied by a color-coded Source Coverage Map and an aligned single-slice reference preview.
    ///
    /// Note: Active slices are streamed outward from the anchor slice (`request.referenceAssetID`
    /// or middle index) so only one full-resolution decoded slice and one reusable scratch pyramid
    /// reside in memory at any moment (ADR-003).
    ///
    /// Args:
    ///   request: Focus-stack merge parameters including ordered assets, excluded slice IDs,
    ///     optional reference anchor ID, and optional longest-edge resolution cap.
    ///   onProgress: Progress callback receiving `(FocusStackStage, Double)` in `[0.0, 1.0]`.
    ///
    /// Returns:
    ///   A `FocusStackResult` containing the 16-bit Display P3 `fusedImage`, CoreAnimation-safe
    ///   8-bit Display P3 `displayPreviewImage` (when `> 3,072 px` or `> 8 bpc`), color-coded
    ///   `coverageMapImage`, anchor `referencePreviewImage`, native pixel dimensions, slice count,
    ///   and elapsed time.
    ///
    /// Throws:
    ///   `FocusStackError` if no active slices remain or decoding/fusion fails, or
    ///   `CancellationError` if the enclosing Swift `Task` is cancelled.
    public func mergeFocusStack(
        _ request: FocusStackRequest,
        onProgress: @Sendable (FocusStackStage, Double) -> Void
    ) async throws -> FocusStackResult {
        let startTime = CFAbsoluteTimeGetCurrent()
        try Task.checkCancellation()

        // 1. Filter excluded slices while preserving bracket order.
        let activeAssets = request.assets.filter { !request.excludedAssetIDs.contains($0.id) }
        guard !activeAssets.isEmpty else {
            throw FocusStackError.insufficientSlices(activeCount: 0)
        }

        // 2. Handle single active slice gracefully without invoking pyramid fusion.
        if activeAssets.count == 1 {
            let soloAsset = activeAssets[0]
            onProgress(.decoding, 0.25)
            try Task.checkCancellation()
            let soloImage = try await decodeSliceAsCGImage(
                asset: soloAsset,
                maxDimension: request.maxWorkingDimension
            )
            try Task.checkCancellation()
            onProgress(.encoding, 0.85)
            let coverage = FocusStackCPUAccumulator.makeSingleSliceCoverageMap(
                reference: soloImage,
                colorSpace: displayP3ColorSpace
            )
            let displayPreview = Self.makeDisplayPreviewImage(
                from: soloImage,
                maxDimension: Self.maxDisplayPreviewDimension,
                colorSpace: displayP3ColorSpace
            )
            onProgress(.encoding, 1.0)
            let elapsed = CFAbsoluteTimeGetCurrent() - startTime
            return FocusStackResult(
                groupID: request.groupID,
                fusedImage: soloImage,
                coverageMapImage: coverage,
                referencePreviewImage: soloImage,
                fusedSliceCount: 1,
                elapsedSeconds: elapsed,
                displayPreviewImage: displayPreview,
                pixelWidth: soloImage.width,
                pixelHeight: soloImage.height
            )
        }

        // 3. Resolve anchor slice index (explicit referenceAssetID or middle focal plane).
        let anchorIndex: Int
        if let refID = request.referenceAssetID,
           let idx = activeAssets.firstIndex(where: { $0.id == refID }) {
            anchorIndex = idx
        } else {
            anchorIndex = activeAssets.count / 2
        }

        // 4. Build outward streaming order: anchor first, then backward branch, then forward branch.
        // Adjacent slices share overlapping sharp planes, maximizing chained alignment accuracy.
        let streamingOrder = Self.buildOutwardOrder(count: activeAssets.count, anchorIndex: anchorIndex)

        // 5. Execute on Apple Silicon Metal GPU if available, otherwise use CPU/Accelerate fallback.
        if let pipelines = resolveMetalPipelines() {
            return try await mergeOnMetal(
                request: request,
                activeAssets: activeAssets,
                anchorIndex: anchorIndex,
                streamingOrder: streamingOrder,
                pipelines: pipelines,
                startTime: startTime,
                onProgress: onProgress
            )
        } else {
            return try await mergeOnCPUFallback(
                request: request,
                activeAssets: activeAssets,
                anchorIndex: anchorIndex,
                streamingOrder: streamingOrder,
                startTime: startTime,
                onProgress: onProgress
            )
        }
    }

    /// Returns a default `FocusStackSliceLoader` backed by `AppleRAWDecoder` and `CIRAWFilter`
    /// for `.localFile(URL)` assets.
    ///
    /// Args:
    ///   rawDecoder: Underlying `RAWDecoder` implementation (defaults to `AppleRAWDecoder()`).
    ///
    /// Returns:
    ///   A `@Sendable` loader closure decoding local RAW and standard images into `CGImage`.
    public static func defaultSliceLoader(
        rawDecoder: any RAWDecoder = AppleRAWDecoder()
    ) -> FocusStackSliceLoader {
        let p3 = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        let sharedCIContext = CIContext(options: [
            .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3) ?? p3,
            .outputColorSpace: p3,
            .cacheIntermediates: false
        ])
        return { asset, maxDimension in
            try Task.checkCancellation()
            switch asset.origin {
            case let .localFile(url):
                return try await Self.decodeLocalURLToCGImage(
                    url: url,
                    assetID: asset.id,
                    maxDimension: maxDimension,
                    rawDecoder: rawDecoder,
                    colorSpace: p3,
                    ciContext: sharedCIContext
                )
            case .photoLibrary:
                throw FocusStackError.photoLibraryLoaderRequired(assetID: asset.id)
            }
        }
    }

    /// Returns the perceptually distinct Display P3 RGB color used in `coverageMapImage`
    /// for a given active slice index.
    ///
    /// Matches the GPU `turboPalette` polynomial in `FocusStackShaders.swift` so SwiftUI
    /// legends align 1:1 with the rendered Source Coverage Map.
    ///
    /// Args:
    ///   index: Zero-based active slice index.
    ///   totalSlices: Total number of active slices fused in the stack.
    ///
    /// Returns:
    ///   Normalized RGB color components in `[0.0, 1.0]`.
    public static func paletteColor(forSliceIndex index: Int, totalSlices: Int) -> SIMD3<Float> {
        let denom = Float(max(totalSlices, 2) - 1)
        let t: Float = totalSlices <= 1
            ? 0.5
            : (0.06 + 0.88 * (Float(max(0, min(index, totalSlices - 1))) / denom))
        let x = max(0.0, min(1.0, t))
        let c0 = SIMD3<Float>(0.11408901, 0.06288341, 0.22483372)
        let c1 = SIMD3<Float>(6.71641950, 3.18228675, 7.57158159)
        let c2 = SIMD3<Float>(-66.0940236, -4.9279827, -10.0943937)
        let c3 = SIMD3<Float>(228.766079, 25.0498669, -91.5410533)
        let c4 = SIMD3<Float>(-334.835156, -69.3174971, 288.585885)
        let c5 = SIMD3<Float>(218.763722, 67.5215057, -305.204578)
        let c6 = SIMD3<Float>(-52.8890348, -21.5452736, 110.517464)
        let col = c0 + x * (c1 + x * (c2 + x * (c3 + x * (c4 + x * (c5 + x * c6)))))
        return simd_clamp(col, SIMD3<Float>(repeating: 0), SIMD3<Float>(repeating: 1))
    }

    // MARK: - Outward Order Helper

    private struct StreamStep {
        let sliceIndex: Int
        let resetChainToAnchor: Bool
    }

    private static func buildOutwardOrder(count: Int, anchorIndex: Int) -> [StreamStep] {
        var steps: [StreamStep] = []
        steps.reserveCapacity(count)
        steps.append(StreamStep(sliceIndex: anchorIndex, resetChainToAnchor: true))

        if anchorIndex > 0 {
            for idx in stride(from: anchorIndex - 1, through: 0, by: -1) {
                steps.append(StreamStep(sliceIndex: idx, resetChainToAnchor: idx == anchorIndex - 1))
            }
        }
        if anchorIndex + 1 < count {
            for idx in (anchorIndex + 1)..<count {
                steps.append(StreamStep(sliceIndex: idx, resetChainToAnchor: idx == anchorIndex + 1))
            }
        }
        return steps
    }

    // MARK: - Lazy Metal Pipeline Resolution

    private func resolveMetalPipelines() -> FocusStackMetalPipelines? {
        lock.withLock {
            if let cachedPipelines {
                return cachedPipelines
            }
            if didAttemptMetalInit {
                return nil
            }
            didAttemptMetalInit = true

            guard MTLCreateSystemDefaultDevice() != nil else {
                return nil
            }
            do {
                let ctx = try providedMetalContext ?? MetalContext()
                let built = try FocusStackMetalPipelines(context: ctx)
                cachedPipelines = built
                return built
            } catch {
                return nil
            }
        }
    }

    // MARK: - Metal GPU Streaming Pipeline (ADR-003)

    private struct LevelDimension {
        let width: Int
        let height: Int
    }

    private static func pyramidDimensions(width: Int, height: Int) -> [LevelDimension] {
        var dims: [LevelDimension] = [LevelDimension(width: width, height: height)]
        var w = width
        var h = height
        while dims.count < 7 && min(w, h) >= 32 {
            w = max(1, (w + 1) / 2)
            h = max(1, (h + 1) / 2)
            dims.append(LevelDimension(width: w, height: h))
        }
        return dims
    }

    private func mergeOnMetal(
        request: FocusStackRequest,
        activeAssets: [PhotoAsset],
        anchorIndex: Int,
        streamingOrder: [StreamStep],
        pipelines: FocusStackMetalPipelines,
        startTime: CFAbsoluteTime,
        onProgress: @Sendable (FocusStackStage, Double) -> Void
    ) async throws -> FocusStackResult {
        let context = pipelines.context
        let device = context.device
        let sliceCount = activeAssets.count
        let sliceSpan = 0.83 / Double(sliceCount)
        let isNaturalMode = (request.mode == .natural)

        // Ensure Core Image transient IOSurface caches are always flushed when stacking exits.
        defer { context.ciContext.clearCaches() }

        // Decode anchor slice first to establish working dimensions & reference preview.
        try Task.checkCancellation()
        onProgress(.decoding, 0.03)
        let anchorAsset = activeAssets[anchorIndex]
        var anchorDecoded: SendableTexture?
        let workW: Int
        let workH: Int
        let referencePreview: CGImage
        do {
            let decoded = try await decodeSliceForMetal(
                asset: anchorAsset,
                maxDimension: request.maxWorkingDimension,
                metalContext: context
            )
            workW = decoded.texture.width
            workH = decoded.texture.height
            // Produce <= 4096 px reference preview CGImage from anchor texture for Before/After Split UI.
            referencePreview = try await readback8BitPreview(
                from: decoded.texture,
                pipelines: pipelines,
                maxDimension: Self.maxDiagnosticOverlayDimension,
                encodeSRGB: false
            )
            anchorDecoded = decoded
        }
        let dims = Self.pyramidDimensions(width: workW, height: workH)

        // Build ~1.6–4 MB alignment proxy (1280 px) for high-precision 40–61 MP registration.
        let anchorProxy: AlignmentProxy = try autoreleasepool {
            guard let rawAnchorProxy = AlignmentProxy.make(from: referencePreview, maxDimension: 1280) else {
                throw FocusStackError.imageDecodeFailed(
                    assetID: anchorAsset.id,
                    reason: "Unable to create anchor alignment proxy."
                )
            }
            return AlignmentProxy(
                width: rawAnchorProxy.width,
                height: rawAnchorProxy.height,
                fullWidth: workW,
                fullHeight: workH,
                luma: rawAnchorProxy.luma,
                rgb8: rawAnchorProxy.rgb8,
                cgImage: rawAnchorProxy.cgImage
            )
        }
        let baseNoiseFloor = FocusStackAligner.estimateNoiseFloor(from: anchorProxy)
        let effectiveNoiseFloor: Float = isNaturalMode ? (baseNoiseFloor * 1.6) : baseNoiseFloor
        let baseInvTwoSigmaSq: Float = 1.0 / (2.0 * 0.08 * 0.08)
        let naturalFineInvTwoSigmaSq: Float = 1.0 / (2.0 * 0.06 * 0.06)

        // Allocate streaming GPU pyramid accumulators and single reusable scratch pyramid (O(1) w.r.t. N).
        var accumBand: [MTLTexture] = []
        var accumWeight: [MTLTexture] = []
        var sliceGaussian: [MTLTexture] = []
        var sliceEnergy: [MTLTexture] = []
        var bestEnergy: [MTLTexture] = []
        accumBand.reserveCapacity(dims.count)
        accumWeight.reserveCapacity(dims.count)
        sliceGaussian.reserveCapacity(dims.count)
        sliceEnergy.reserveCapacity(dims.count)
        bestEnergy.reserveCapacity(dims.count)

        for dim in dims {
            accumBand.append(try makePrivateTexture(
                device: device, format: .rgba16Float, width: dim.width, height: dim.height,
                usage: [.shaderRead, .shaderWrite]
            ))
            accumWeight.append(try makePrivateTexture(
                device: device, format: .r32Float, width: dim.width, height: dim.height,
                usage: [.shaderRead, .shaderWrite]
            ))
            sliceGaussian.append(try makePrivateTexture(
                device: device, format: .rgba16Float, width: dim.width, height: dim.height,
                usage: [.shaderRead, .shaderWrite]
            ))
            sliceEnergy.append(try makePrivateTexture(
                device: device, format: .r32Float, width: dim.width, height: dim.height,
                usage: [.shaderRead, .shaderWrite]
            ))
            bestEnergy.append(try makePrivateTexture(
                device: device, format: .r32Float, width: dim.width, height: dim.height,
                usage: [.shaderRead, .shaderWrite]
            ))
        }

        var scratchEnergyB: MTLTexture? = try makePrivateTexture(
            device: device, format: .r32Float, width: workW, height: workH,
            usage: [.shaderRead, .shaderWrite]
        )
        var winnerIndex: MTLTexture? = try makePrivateTexture(
            device: device, format: .r16Uint, width: workW, height: workH,
            usage: [.shaderRead, .shaderWrite]
        )

        // Clear accumulators, per-level peak energy, and level-0 winner buffers on background GPU queue.
        try await encodeAndCommit(queue: context.decodeCommandQueue) { cb in
            guard let enc = cb.makeComputeCommandEncoder(),
                  let activeWinnerIndex = winnerIndex else {
                throw FocusStackError.metalPipelineError("Failed creating clear compute encoder.")
            }
            for (l, dim) in dims.enumerated() {
                var u = LevelSizeUniforms(
                    levelSize: SIMD2<UInt32>(UInt32(dim.width), UInt32(dim.height)),
                    coarseSize: .zero
                )
                enc.setComputePipelineState(pipelines.clearLevel)
                enc.setTexture(accumBand[l], index: 0)
                enc.setTexture(accumWeight[l], index: 1)
                enc.setTexture(bestEnergy[l], index: 2)
                enc.setBytes(&u, length: MemoryLayout<LevelSizeUniforms>.stride, index: 0)
                Self.dispatch2D(encoder: enc, pipeline: pipelines.clearLevel, width: dim.width, height: dim.height)
            }
            var u0 = LevelSizeUniforms(
                levelSize: SIMD2<UInt32>(UInt32(workW), UInt32(workH)),
                coarseSize: .zero
            )
            enc.setComputePipelineState(pipelines.clearWinners)
            enc.setTexture(bestEnergy[0], index: 0)
            enc.setTexture(activeWinnerIndex, index: 1)
            enc.setBytes(&u0, length: MemoryLayout<LevelSizeUniforms>.stride, index: 0)
            Self.dispatch2D(encoder: enc, pipeline: pipelines.clearWinners, width: workW, height: workH)
            enc.endEncoding()
        }

        // Stream every slice one-by-one outward from the anchor.
        var prevProxy: AlignmentProxy = anchorProxy
        var prevChainInv: simd_float3x3 = matrix_identity_float3x3

        for (stepIdx, step) in streamingOrder.enumerated() {
            try Task.checkCancellation()
            let baseProgress = 0.05 + Double(stepIdx) * sliceSpan
            let asset = activeAssets[step.sliceIndex]

            if step.resetChainToAnchor {
                prevProxy = anchorProxy
                prevChainInv = matrix_identity_float3x3
            }

            // Stage 1: Decode single slice (reuse already-decoded anchor on step 0, then release it).
            let sliceBox: SendableTexture
            let sliceProxy: AlignmentProxy
            if step.sliceIndex == anchorIndex, let cachedAnchor = anchorDecoded {
                onProgress(.decoding, baseProgress)
                sliceBox = cachedAnchor
                anchorDecoded = nil
                sliceProxy = anchorProxy
            } else {
                onProgress(.decoding, baseProgress)
                let decoded = try await decodeSliceForMetal(
                    asset: asset,
                    maxDimension: request.maxWorkingDimension,
                    metalContext: context
                )
                try Task.checkCancellation()
                let proxy = try await makeGPUAlignmentProxy(
                    from: decoded.texture,
                    pipelines: pipelines,
                    maxDimension: 1280
                )
                sliceBox = decoded
                sliceProxy = proxy
            }

            // Stage 2: Align slice to neighbor / anchor.
            try Task.checkCancellation()
            onProgress(.aligning, baseProgress + 0.35 * sliceSpan)

            let fullTransform: FocusStackAlignmentTransform
            if step.sliceIndex == anchorIndex {
                fullTransform = .identity
            } else {
                let capturedPrevProxy = prevProxy
                let capturedPrevChain = prevChainInv
                let (chainedInv, residual) = await Task.detached(priority: .userInitiated) {
                    autoreleasepool {
                        let (relInv, relErr) = FocusStackAligner.estimateProxyInverseTransform(
                            moving: sliceProxy,
                            reference: capturedPrevProxy
                        )
                        let composed = relInv * capturedPrevChain
                        // Also check direct registration against anchor; pick whichever aligns tighter.
                        if capturedPrevChain != matrix_identity_float3x3 {
                            let (directInv, directErr) = FocusStackAligner.estimateProxyInverseTransform(
                                moving: sliceProxy,
                                reference: anchorProxy,
                                initialProxyInv: composed
                            )
                            let composedErr = FocusStackAligner.evaluateRobustResidual(
                                moving: sliceProxy,
                                reference: anchorProxy,
                                invTransform: composed
                            )
                            if directErr < composedErr * 0.99 {
                                return (directInv, directErr)
                            }
                            return (composed, min(relErr, composedErr))
                        }
                        return (composed, relErr)
                    }
                }.value

                prevProxy = sliceProxy
                prevChainInv = chainedInv

                fullTransform = FocusStackAligner.makeFullResolutionTransform(
                    proxyInv: chainedInv,
                    anchor: anchorProxy,
                    moving: sliceProxy,
                    workingWidth: workW,
                    workingHeight: workH,
                    sourceWidth: sliceBox.width,
                    sourceHeight: sliceBox.height,
                    residual: residual
                )
            }

            // Stage 3: Warp into linear light, build Gaussian pyramid, compute edge-stopped focus energy, and accumulate on GPU.
            try Task.checkCancellation()
            onProgress(.fusing, baseProgress + 0.65 * sliceSpan)

            let isAnchorSlice = (step.sliceIndex == anchorIndex)
            let modeFlags: UInt32 = (isNaturalMode ? 1 : 0) | (isAnchorSlice ? 2 : 0)

            try await encodeAndCommit(queue: context.decodeCommandQueue) { cb in
                guard let enc = cb.makeComputeCommandEncoder(),
                      let activeScratchEnergyB = scratchEnergyB,
                      let activeWinnerIndex = winnerIndex else {
                    throw FocusStackError.metalPipelineError("Failed creating fusion compute encoder.")
                }

                // 3a. Convert sRGB Display P3 -> linear light & warp source slice -> sliceGaussian[0]
                var warpU = WarpUniforms(
                    invTransform: fullTransform.invTransform,
                    rgbGain: fullTransform.rgbGain,
                    dstSize: SIMD2<UInt32>(UInt32(workW), UInt32(workH)),
                    srcSize: SIMD2<UInt32>(UInt32(sliceBox.width), UInt32(sliceBox.height)),
                    isIdentity: fullTransform.isIdentity ? 1 : 0
                )
                enc.setComputePipelineState(pipelines.warpSlice)
                enc.setTexture(sliceBox.texture, index: 0)
                enc.setTexture(sliceGaussian[0], index: 1)
                enc.setBytes(&warpU, length: MemoryLayout<WarpUniforms>.stride, index: 0)
                Self.dispatch2D(encoder: enc, pipeline: pipelines.warpSlice, width: workW, height: workH)

                // 3b. Build linear-light Gaussian pyramid for this slice
                for l in 0..<(dims.count - 1) {
                    let srcDim = dims[l]
                    let dstDim = dims[l + 1]
                    var dsU = LevelSizeUniforms(
                        levelSize: SIMD2<UInt32>(UInt32(dstDim.width), UInt32(dstDim.height)),
                        coarseSize: SIMD2<UInt32>(UInt32(srcDim.width), UInt32(srcDim.height))
                    )
                    enc.setComputePipelineState(pipelines.downsample)
                    enc.setTexture(sliceGaussian[l], index: 0)
                    enc.setTexture(sliceGaussian[l + 1], index: 1)
                    enc.setBytes(&dsU, length: MemoryLayout<LevelSizeUniforms>.stride, index: 0)
                    Self.dispatch2D(encoder: enc, pipeline: pipelines.downsample, width: dstDim.width, height: dstDim.height)
                }

                // 3c. Build edge-stopped focus energy pyramid and accumulate symmetrically per level
                let totalLevels = dims.count
                for l in 0..<totalLevels {
                    let dim = dims[l]
                    let isBase = (l == totalLevels - 1)
                    let coarseTex = isBase ? sliceGaussian[l] : sliceGaussian[l + 1]
                    let coarseDim = isBase ? dim : dims[l + 1]

                    let power: Float
                    let epsilon: Float = 1e-6
                    if isNaturalMode {
                        power = 8.0
                    } else if totalLevels == 1 {
                        power = 4.25
                    } else if isBase {
                        power = 3.5
                    } else {
                        let frac = Float(l) / Float(max(1, totalLevels - 2))
                        power = 4.5 - 1.0 * frac
                    }

                    var accU = AccumulateUniforms(
                        levelSize: SIMD2<UInt32>(UInt32(dim.width), UInt32(dim.height)),
                        coarseSize: SIMD2<UInt32>(UInt32(coarseDim.width), UInt32(coarseDim.height)),
                        sliceIndex: UInt32(step.sliceIndex),
                        updateWinner: (l == 0) ? 1 : 0,
                        isBaseLevel: isBase ? 1 : 0,
                        modeFlags: modeFlags,
                        weightPower: power,
                        energyEpsilon: epsilon,
                        noiseFloor: effectiveNoiseFloor
                    )

                    if l == 0 {
                        enc.setComputePipelineState(pipelines.computeEnergy)
                        enc.setTexture(sliceGaussian[0], index: 0)
                        enc.setTexture(coarseTex, index: 1)
                        enc.setTexture(sliceEnergy[0], index: 2)
                        enc.setBytes(&accU, length: MemoryLayout<AccumulateUniforms>.stride, index: 0)
                        Self.dispatch2D(encoder: enc, pipeline: pipelines.computeEnergy, width: dim.width, height: dim.height)
                    } else {
                        let prevDim = dims[l - 1]
                        var dsEnergyU = LevelSizeUniforms(
                            levelSize: SIMD2<UInt32>(UInt32(dim.width), UInt32(dim.height)),
                            coarseSize: SIMD2<UInt32>(UInt32(prevDim.width), UInt32(prevDim.height)),
                            flags: isNaturalMode ? 1 : 0
                        )
                        enc.setComputePipelineState(pipelines.downsampleEnergy)
                        enc.setTexture(sliceEnergy[l - 1], index: 0)
                        enc.setTexture(sliceGaussian[l], index: 1)
                        enc.setTexture(sliceEnergy[l], index: 2)
                        enc.setBytes(&dsEnergyU, length: MemoryLayout<LevelSizeUniforms>.stride, index: 0)
                        Self.dispatch2D(encoder: enc, pipeline: pipelines.downsampleEnergy, width: dim.width, height: dim.height)
                    }

                    if l == 0 {
                        let invTwoSigmaSq = isNaturalMode ? naturalFineInvTwoSigmaSq : baseInvTwoSigmaSq
                        var lvlU = LevelSizeUniforms(
                            levelSize: SIMD2<UInt32>(UInt32(dim.width), UInt32(dim.height)),
                            coarseSize: .zero,
                            param0: invTwoSigmaSq
                        )
                        enc.setComputePipelineState(pipelines.blurEnergyH)
                        enc.setTexture(sliceEnergy[0], index: 0)
                        enc.setTexture(activeScratchEnergyB, index: 1)
                        enc.setTexture(sliceGaussian[0], index: 2)
                        enc.setBytes(&lvlU, length: MemoryLayout<LevelSizeUniforms>.stride, index: 0)
                        Self.dispatch2D(encoder: enc, pipeline: pipelines.blurEnergyH, width: dim.width, height: dim.height)

                        enc.setComputePipelineState(pipelines.blurEnergyV)
                        enc.setTexture(activeScratchEnergyB, index: 0)
                        enc.setTexture(sliceEnergy[0], index: 1)
                        enc.setTexture(sliceGaussian[0], index: 2)
                        enc.setBytes(&lvlU, length: MemoryLayout<LevelSizeUniforms>.stride, index: 0)
                        Self.dispatch2D(encoder: enc, pipeline: pipelines.blurEnergyV, width: dim.width, height: dim.height)

                        if isNaturalMode {
                            // Second edge-stopping regularization pass on Level 0 creates a smooth,
                            // continuous Depth Map surface without bleeding across silhouette edges.
                            enc.setComputePipelineState(pipelines.blurEnergyH)
                            enc.setTexture(sliceEnergy[0], index: 0)
                            enc.setTexture(activeScratchEnergyB, index: 1)
                            enc.setTexture(sliceGaussian[0], index: 2)
                            enc.setBytes(&lvlU, length: MemoryLayout<LevelSizeUniforms>.stride, index: 0)
                            Self.dispatch2D(encoder: enc, pipeline: pipelines.blurEnergyH, width: dim.width, height: dim.height)

                            enc.setComputePipelineState(pipelines.blurEnergyV)
                            enc.setTexture(activeScratchEnergyB, index: 0)
                            enc.setTexture(sliceEnergy[0], index: 1)
                            enc.setTexture(sliceGaussian[0], index: 2)
                            enc.setBytes(&lvlU, length: MemoryLayout<LevelSizeUniforms>.stride, index: 0)
                            Self.dispatch2D(encoder: enc, pipeline: pipelines.blurEnergyV, width: dim.width, height: dim.height)
                        }
                    }

                    enc.setComputePipelineState(pipelines.accumulateLevel)
                    enc.setTexture(sliceGaussian[l], index: 0)
                    enc.setTexture(coarseTex, index: 1)
                    enc.setTexture(sliceEnergy[l], index: 2)
                    enc.setTexture(accumBand[l], index: 3)
                    enc.setTexture(accumWeight[l], index: 4)
                    enc.setTexture(bestEnergy[l], index: 5)
                    enc.setTexture(activeWinnerIndex, index: 6)
                    enc.setBytes(&accU, length: MemoryLayout<AccumulateUniforms>.stride, index: 0)
                    Self.dispatch2D(encoder: enc, pipeline: pipelines.accumulateLevel, width: dim.width, height: dim.height)
                }

                enc.endEncoding()
            }
            // Periodically flush Core Image IOSurface caches every 4 slices so 150-slice RAW stacks stay < 1.2 GB.
            if (stepIdx + 1) % 4 == 0 {
                context.ciContext.clearCaches()
            }
            // `sliceBox` drops out of scope immediately, freeing decoded GPU memory before next slice.
        }

        // Release intermediate energy/weight/guided-scratch GPU pyramids immediately (~800 MB freed before Stage 4).
        accumWeight.removeAll(keepingCapacity: false)
        sliceEnergy.removeAll(keepingCapacity: false)
        bestEnergy.removeAll(keepingCapacity: false)
        scratchEnergyB = nil

        // Stage 4: Collapse fused Laplacian pyramid into level-0 fusedTexture (reusing existing buffers).
        try Task.checkCancellation()
        onProgress(.fusing, 0.90)

        var fusedTexture: MTLTexture?
        if dims.count == 1 {
            fusedTexture = accumBand[0]
        } else {
            try await encodeAndCommit(queue: context.decodeCommandQueue) { cb in
                guard let enc = cb.makeComputeCommandEncoder() else {
                    throw FocusStackError.metalPipelineError("Failed creating pyramid collapse encoder.")
                }
                for l in stride(from: dims.count - 2, through: 0, by: -1) {
                    let dim = dims[l]
                    let coarseSource = (l == dims.count - 2) ? accumBand[l + 1] : sliceGaussian[l + 1]
                    var u = LevelSizeUniforms(
                        levelSize: SIMD2<UInt32>(UInt32(dim.width), UInt32(dim.height)),
                        coarseSize: SIMD2<UInt32>(UInt32(dims[l + 1].width), UInt32(dims[l + 1].height))
                    )
                    enc.setComputePipelineState(pipelines.collapseLevel)
                    enc.setTexture(coarseSource, index: 0)
                    enc.setTexture(accumBand[l], index: 1)
                    enc.setTexture(sliceGaussian[l], index: 2)
                    enc.setBytes(&u, length: MemoryLayout<LevelSizeUniforms>.stride, index: 0)
                    Self.dispatch2D(encoder: enc, pipeline: pipelines.collapseLevel, width: dim.width, height: dim.height)
                }
                enc.endEncoding()
            }
            fusedTexture = sliceGaussian[0]
        }
        // Release all remaining multi-level pyramid bands except the retained level-0 `fusedTexture` (~530+ MB freed).
        accumBand.removeAll(keepingCapacity: false)
        sliceGaussian.removeAll(keepingCapacity: false)

        // Stage 5: Finalize full-resolution 16-bit Display P3 fused master + <= 4096 px Source Coverage Map.
        try Task.checkCancellation()
        onProgress(.encoding, 0.94)

        let shared16Desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Unorm,
            width: workW,
            height: workH,
            mipmapped: false
        )
        shared16Desc.usage = [.shaderWrite, .shaderRead]
        shared16Desc.storageMode = .shared
        var output16Tex: MTLTexture? = device.makeTexture(descriptor: shared16Desc)
        guard output16Tex != nil else {
            throw FocusStackError.metalPipelineError("Unable to allocate 16-bit output texture.")
        }

        let (covW, covH) = Self.cappedDimensions(
            width: workW,
            height: workH,
            maxDimension: Self.maxDiagnosticOverlayDimension
        )
        let sharedMapDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: covW,
            height: covH,
            mipmapped: false
        )
        sharedMapDesc.usage = [.shaderWrite, .shaderRead]
        sharedMapDesc.storageMode = .shared
        var coverageTex: MTLTexture? = device.makeTexture(descriptor: sharedMapDesc)
        guard coverageTex != nil else {
            throw FocusStackError.metalPipelineError("Unable to allocate coverage map texture.")
        }

        try await encodeAndCommit(queue: context.decodeCommandQueue) { cb in
            guard let enc = cb.makeComputeCommandEncoder(),
                  let activeFusedTexture = fusedTexture,
                  let activeWinnerIndex = winnerIndex,
                  let activeOutput16Tex = output16Tex,
                  let activeCoverageTex = coverageTex else {
                throw FocusStackError.metalPipelineError("Failed creating finalization encoder.")
            }

            var outU = LevelSizeUniforms(
                levelSize: SIMD2<UInt32>(UInt32(workW), UInt32(workH)),
                coarseSize: .zero
            )
            enc.setComputePipelineState(pipelines.finalize16Bit)
            enc.setTexture(activeFusedTexture, index: 0)
            enc.setTexture(activeOutput16Tex, index: 1)
            enc.setBytes(&outU, length: MemoryLayout<LevelSizeUniforms>.stride, index: 0)
            Self.dispatch2D(encoder: enc, pipeline: pipelines.finalize16Bit, width: workW, height: workH)

            var mapU = CoverageUniforms(
                dstSize: SIMD2<UInt32>(UInt32(covW), UInt32(covH)),
                srcSize: SIMD2<UInt32>(UInt32(workW), UInt32(workH)),
                sliceCount: UInt32(sliceCount)
            )
            enc.setComputePipelineState(pipelines.renderCoverageMap)
            enc.setTexture(activeWinnerIndex, index: 0)
            enc.setTexture(activeFusedTexture, index: 1)
            enc.setTexture(activeCoverageTex, index: 2)
            enc.setBytes(&mapU, length: MemoryLayout<CoverageUniforms>.stride, index: 0)
            Self.dispatch2D(encoder: enc, pipeline: pipelines.renderCoverageMap, width: covW, height: covH)

            enc.endEncoding()
        }
        // Drop level-0 `.private` fused & winner GPU textures (~400 MB) before allocating CPU `Data` for CGImage readback.
        fusedTexture = nil
        winnerIndex = nil

        let fusedCG: CGImage = try {
            guard let tex16 = output16Tex,
                  let cg = readShared16BitTextureToCGImage(tex16, colorSpace: context.displayP3ColorSpace) else {
                throw FocusStackError.outputEncodingFailed("Failed creating 16-bit Display P3 CGImage from GPU output.")
            }
            return cg
        }()
        output16Tex = nil

        let coverageCG: CGImage? = {
            guard let texCov = coverageTex else { return nil }
            return readShared8BitTextureToCGImage(texCov, colorSpace: context.displayP3ColorSpace)
        }()
        coverageTex = nil

        let displayPreview = Self.makeDisplayPreviewImage(
            from: fusedCG,
            maxDimension: Self.maxDisplayPreviewDimension,
            colorSpace: context.displayP3ColorSpace
        )

        onProgress(.encoding, 1.0)
        let elapsed = CFAbsoluteTimeGetCurrent() - startTime
        return FocusStackResult(
            groupID: request.groupID,
            fusedImage: fusedCG,
            coverageMapImage: coverageCG,
            referencePreviewImage: referencePreview,
            fusedSliceCount: sliceCount,
            elapsedSeconds: elapsed,
            displayPreviewImage: displayPreview,
            pixelWidth: fusedCG.width,
            pixelHeight: fusedCG.height
        )
    }

    // MARK: - CPU / Accelerate Streaming Fallback (Headless CI)

    private func mergeOnCPUFallback(
        request: FocusStackRequest,
        activeAssets: [PhotoAsset],
        anchorIndex: Int,
        streamingOrder: [StreamStep],
        startTime: CFAbsoluteTime,
        onProgress: @Sendable (FocusStackStage, Double) -> Void
    ) async throws -> FocusStackResult {
        let sliceCount = activeAssets.count
        let sliceSpan = 0.83 / Double(sliceCount)

        try Task.checkCancellation()
        onProgress(.decoding, 0.03)
        let anchorAsset = activeAssets[anchorIndex]
        let anchorImage = try await decodeSliceAsCGImage(
            asset: anchorAsset,
            maxDimension: request.maxWorkingDimension
        )
        let workW = anchorImage.width
        let workH = anchorImage.height

        let anchorProxy: AlignmentProxy = try autoreleasepool {
            guard let proxy = AlignmentProxy.make(from: anchorImage, maxDimension: 1280) else {
                throw FocusStackError.imageDecodeFailed(
                    assetID: anchorAsset.id,
                    reason: "Unable to create CPU anchor alignment proxy."
                )
            }
            return proxy
        }
        let noiseFloor = FocusStackAligner.estimateNoiseFloor(from: anchorProxy)
        let accumulator = FocusStackCPUAccumulator(
            width: workW,
            height: workH,
            mode: request.mode,
            noiseFloor: noiseFloor
        )
        var prevProxy = anchorProxy
        var prevChainInv = matrix_identity_float3x3

        defer { resolveDecodeCIContext().clearCaches() }

        for (stepIdx, step) in streamingOrder.enumerated() {
            try Task.checkCancellation()
            let baseProgress = 0.05 + Double(stepIdx) * sliceSpan
            let asset = activeAssets[step.sliceIndex]

            if step.resetChainToAnchor {
                prevProxy = anchorProxy
                prevChainInv = matrix_identity_float3x3
            }

            onProgress(.decoding, baseProgress)
            let sliceCG: CGImage
            if step.sliceIndex == anchorIndex {
                sliceCG = anchorImage
            } else {
                sliceCG = try await decodeSliceAsCGImage(
                    asset: asset,
                    maxDimension: request.maxWorkingDimension
                )
            }

            try Task.checkCancellation()
            onProgress(.aligning, baseProgress + 0.35 * sliceSpan)

            let fullTransform: FocusStackAlignmentTransform
            if step.sliceIndex == anchorIndex {
                fullTransform = .identity
            } else {
                let sliceProxy: AlignmentProxy = try autoreleasepool {
                    guard let proxy = AlignmentProxy.make(from: sliceCG, maxDimension: 1280) else {
                        throw FocusStackError.imageDecodeFailed(
                            assetID: asset.id,
                            reason: "Unable to build CPU alignment proxy."
                        )
                    }
                    return proxy
                }
                let capturedPrevProxy = prevProxy
                let capturedPrevChain = prevChainInv
                let (chainedInv, residual) = await Task.detached(priority: .userInitiated) {
                    autoreleasepool {
                        let (relInv, relErr) = FocusStackAligner.estimateProxyInverseTransform(
                            moving: sliceProxy,
                            reference: capturedPrevProxy
                        )
                        let composed = relInv * capturedPrevChain
                        if capturedPrevChain != matrix_identity_float3x3 {
                            let (directInv, directErr) = FocusStackAligner.estimateProxyInverseTransform(
                                moving: sliceProxy,
                                reference: anchorProxy,
                                initialProxyInv: composed
                            )
                            let composedErr = FocusStackAligner.evaluateRobustResidual(
                                moving: sliceProxy,
                                reference: anchorProxy,
                                invTransform: composed
                            )
                            if directErr < composedErr * 0.99 {
                                return (directInv, directErr)
                            }
                            return (composed, min(relErr, composedErr))
                        }
                        return (composed, relErr)
                    }
                }.value

                prevProxy = sliceProxy
                prevChainInv = chainedInv

                fullTransform = FocusStackAligner.makeFullResolutionTransform(
                    proxyInv: chainedInv,
                    anchor: anchorProxy,
                    moving: sliceProxy,
                    workingWidth: workW,
                    workingHeight: workH,
                    sourceWidth: sliceCG.width,
                    sourceHeight: sliceCG.height,
                    residual: residual
                )
            }

            try Task.checkCancellation()
            onProgress(.fusing, baseProgress + 0.65 * sliceSpan)

            try autoreleasepool {
                guard let rgba = FocusStackCPUAccumulator.extractRGBAFloat(
                    from: sliceCG,
                    colorSpace: displayP3ColorSpace
                ) else {
                    throw FocusStackError.imageDecodeFailed(
                        assetID: asset.id,
                        reason: "Failed extracting Display P3 float buffer."
                    )
                }

                accumulator.accumulateSlice(
                    rgba: rgba,
                    srcWidth: sliceCG.width,
                    srcHeight: sliceCG.height,
                    sliceIndex: step.sliceIndex,
                    isAnchorSlice: step.sliceIndex == anchorIndex,
                    transform: fullTransform
                )
            }

            if (stepIdx + 1) % 4 == 0 {
                resolveDecodeCIContext().clearCaches()
            }
        }

        try Task.checkCancellation()
        onProgress(.fusing, 0.90)
        onProgress(.encoding, 0.94)

        guard let output = accumulator.finalize(colorSpace: displayP3ColorSpace, sliceCount: sliceCount) else {
            throw FocusStackError.outputEncodingFailed("CPU fallback failed finalizing fused CGImage.")
        }

        let displayPreview = Self.makeDisplayPreviewImage(
            from: output.fused,
            maxDimension: Self.maxDisplayPreviewDimension,
            colorSpace: displayP3ColorSpace
        )

        onProgress(.encoding, 1.0)
        let elapsed = CFAbsoluteTimeGetCurrent() - startTime
        return FocusStackResult(
            groupID: request.groupID,
            fusedImage: output.fused,
            coverageMapImage: output.coverageMap,
            referencePreviewImage: anchorImage,
            fusedSliceCount: sliceCount,
            elapsedSeconds: elapsed,
            displayPreviewImage: displayPreview,
            pixelWidth: output.fused.width,
            pixelHeight: output.fused.height
        )
    }

    // MARK: - Slice Decoding Helpers (GPU & CPU)

    private func decodeSliceForMetal(
        asset: PhotoAsset,
        maxDimension: Int?,
        metalContext: MetalContext
    ) async throws -> SendableTexture {
        try Task.checkCancellation()
        switch asset.origin {
        case let .localFile(url):
            do {
                return try await rawDecoder.decodeGPU(
                    from: url,
                    maxDimension: maxDimension,
                    metalContext: metalContext
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Fall back to customSliceLoader (if supplied) or CGImage decode + upload if GPU RAW failed.
                if let customSliceLoader {
                    let cgImage = try await customSliceLoader(asset, maxDimension)
                    return try await uploadCGImageToNonMipTexture(
                        cgImage: cgImage,
                        maxDimension: maxDimension,
                        metalContext: metalContext
                    )
                }
                let cg = try await Self.decodeLocalURLToCGImage(
                    url: url,
                    assetID: asset.id,
                    maxDimension: maxDimension,
                    rawDecoder: rawDecoder,
                    colorSpace: metalContext.displayP3ColorSpace,
                    ciContext: metalContext.ciContext
                )
                return try await uploadCGImageToNonMipTexture(
                    cgImage: cg,
                    maxDimension: maxDimension,
                    metalContext: metalContext
                )
            }
        case .photoLibrary:
            guard let customSliceLoader else {
                throw FocusStackError.photoLibraryLoaderRequired(assetID: asset.id)
            }
            let cgImage = try await customSliceLoader(asset, maxDimension)
            return try await uploadCGImageToNonMipTexture(
                cgImage: cgImage,
                maxDimension: maxDimension,
                metalContext: metalContext
            )
        }
    }

    private func decodeSliceAsCGImage(
        asset: PhotoAsset,
        maxDimension: Int?
    ) async throws -> CGImage {
        try Task.checkCancellation()
        if let customSliceLoader {
            let loaded = try await customSliceLoader(asset, maxDimension)
            return Self.downscaleIfNeeded(loaded, maxDimension: maxDimension, colorSpace: displayP3ColorSpace)
        }

        switch asset.origin {
        case let .localFile(url):
            return try await Self.decodeLocalURLToCGImage(
                url: url,
                assetID: asset.id,
                maxDimension: maxDimension,
                rawDecoder: rawDecoder,
                colorSpace: displayP3ColorSpace,
                ciContext: resolveDecodeCIContext()
            )
        case .photoLibrary:
            throw FocusStackError.photoLibraryLoaderRequired(assetID: asset.id)
        }
    }

    private func resolveDecodeCIContext() -> CIContext {
        if let ctx = providedMetalContext?.ciContext {
            return ctx
        }
        return lock.withLock {
            if let pipelineCtx = cachedPipelines?.context.ciContext {
                return pipelineCtx
            }
            if let existing = cachedFallbackCIContext {
                return existing
            }
            let created = CIContext(options: [
                .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3) ?? displayP3ColorSpace,
                .outputColorSpace: displayP3ColorSpace,
                .cacheIntermediates: false
            ])
            cachedFallbackCIContext = created
            return created
        }
    }

    private static func decodeLocalURLToCGImage(
        url: URL,
        assetID: String,
        maxDimension: Int?,
        rawDecoder: any RAWDecoder,
        colorSpace: CGColorSpace,
        ciContext: CIContext
    ) async throws -> CGImage {
        try Task.checkCancellation()
        let rendered: CGImage? = await Task.detached(priority: .userInitiated) {
            autoreleasepool {
                let isRAW = EXIFExtractor.isRAWURL(url)

                var ciImage: CIImage?
                if isRAW, let rawFilter = CIRAWFilter(imageURL: url) {
                    rawFilter.isDraftModeEnabled = false
                    if let maxDim = maxDimension, maxDim > 0 {
                        let maxSide = max(rawFilter.nativeSize.width, rawFilter.nativeSize.height)
                        if maxSide > CGFloat(maxDim) {
                            rawFilter.scaleFactor = max(0.125, min(1.0, Float(CGFloat(maxDim) / maxSide)))
                        }
                    }
                    ciImage = rawFilter.outputImage
                } else {
                    ciImage = CIImage(contentsOf: url, options: [.applyOrientationProperty: true])
                }

                if var img = ciImage {
                    let origin = img.extent.origin
                    if origin != .zero {
                        img = img.transformed(by: CGAffineTransform(translationX: -origin.x, y: -origin.y))
                    }
                    if let maxDim = maxDimension, maxDim > 0 {
                        let maxSide = max(img.extent.width, img.extent.height)
                        if maxSide > CGFloat(maxDim) {
                            let scale = CGFloat(maxDim) / maxSide
                            img = img.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                        }
                    }
                    let cg = ciContext.createCGImage(
                        img,
                        from: img.extent.integral,
                        format: .RGBA16,
                        colorSpace: colorSpace,
                        deferred: false
                    )
                    ciContext.clearCaches()
                    return cg
                }
                return nil
            }
        }.value

        if let rendered {
            return rendered
        }

        // Final fallback via AppleRAWDecoder preview extractor
        let fallbackCap = maxDimension ?? 4096
        do {
            return try await rawDecoder.decodePreview(from: url, maxPixelSize: fallbackCap)
        } catch {
            throw FocusStackError.imageDecodeFailed(assetID: assetID, reason: error.localizedDescription)
        }
    }

    private static func downscaleIfNeeded(
        _ image: CGImage,
        maxDimension: Int?,
        colorSpace: CGColorSpace
    ) -> CGImage {
        guard let maxDim = maxDimension, maxDim > 0 else { return image }
        let maxSide = max(image.width, image.height)
        guard maxSide > maxDim else { return image }
        return autoreleasepool {
            let scale = Double(maxDim) / Double(maxSide)
            let w = max(1, Int((Double(image.width) * scale).rounded()))
            let h = max(1, Int((Double(image.height) * scale).rounded()))

            let bitmapInfo = CGBitmapInfo(
                rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue
            )
            guard let ctx = CGContext(
                data: nil,
                width: w,
                height: h,
                bitsPerComponent: 16,
                bytesPerRow: w * 8,
                space: colorSpace,
                bitmapInfo: bitmapInfo.rawValue
            ) else {
                return image
            }
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return ctx.makeImage() ?? image
        }
    }

    private func uploadCGImageToNonMipTexture(
        cgImage: CGImage,
        maxDimension: Int?,
        metalContext: MetalContext
    ) async throws -> SendableTexture {
        let (prepared, width, height): (CIImage, Int, Int) = autoreleasepool {
            var ciImage = CIImage(cgImage: cgImage)
            if let maxDim = maxDimension, maxDim > 0 {
                let maxSide = max(ciImage.extent.width, ciImage.extent.height)
                if maxSide > CGFloat(maxDim) {
                    let scale = CGFloat(maxDim) / maxSide
                    ciImage = ciImage.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                }
            }
            let w = max(1, Int(ciImage.extent.width.rounded()))
            let h = max(1, Int(ciImage.extent.height.rounded()))
            return (ciImage, w, h)
        }

        let texture = try makePrivateTexture(
            device: metalContext.device,
            format: .rgba16Float,
            width: width,
            height: height,
            usage: [.shaderRead, .shaderWrite]
        )
        let box = SendableTexture(texture)
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let result: Result<Void, Error> = autoreleasepool {
                    do {
                        let dest = CIRenderDestination(
                            width: width,
                            height: height,
                            pixelFormat: .rgba16Float,
                            commandBuffer: nil,
                            mtlTextureProvider: { box.texture }
                        )
                        dest.colorSpace = metalContext.displayP3ColorSpace
                        dest.isFlipped = true
                        let task = try metalContext.ciContext.startTask(
                            toRender: prepared,
                            from: bounds,
                            to: dest,
                            at: .zero
                        )
                        _ = try task.waitUntilCompleted()
                        return .success(())
                    } catch {
                        return .failure(FocusStackError.metalPipelineError(error.localizedDescription))
                    }
                }
                continuation.resume(with: result)
            }
        }
        return box
    }

    // MARK: - Metal Texture Allocation, Dispatch, & Readback Helpers

    private func makePrivateTexture(
        device: MTLDevice,
        format: MTLPixelFormat,
        width: Int,
        height: Int,
        usage: MTLTextureUsage
    ) throws -> MTLTexture {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: format,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.usage = usage
        desc.storageMode = .private
        guard let tex = device.makeTexture(descriptor: desc) else {
            throw FocusStackError.metalPipelineError("Failed allocating \(width)x\(height) Metal texture.")
        }
        return tex
    }

    private func makeGPUAlignmentProxy(
        from sourceTexture: MTLTexture,
        pipelines: FocusStackMetalPipelines,
        maxDimension: Int
    ) async throws -> AlignmentProxy {
        let fullW = sourceTexture.width
        let fullH = sourceTexture.height
        let maxSide = max(fullW, fullH)
        let scale = maxSide > maxDimension ? Double(maxDimension) / Double(maxSide) : 1.0
        let proxyW = max(8, Int((Double(fullW) * scale).rounded()))
        let proxyH = max(8, Int((Double(fullH) * scale).rounded()))

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: proxyW,
            height: proxyH,
            mipmapped: false
        )
        desc.usage = [.shaderWrite, .shaderRead]
        desc.storageMode = .shared
        guard let sharedTex = pipelines.context.device.makeTexture(descriptor: desc) else {
            throw FocusStackError.metalPipelineError("Unable to allocate alignment proxy texture.")
        }

        try await encodeAndCommit(queue: pipelines.context.decodeCommandQueue) { cb in
            guard let enc = cb.makeComputeCommandEncoder() else {
                throw FocusStackError.metalPipelineError("Failed creating alignment proxy encoder.")
            }
            var u = LevelSizeUniforms(
                levelSize: SIMD2<UInt32>(UInt32(proxyW), UInt32(proxyH)),
                coarseSize: SIMD2<UInt32>(UInt32(fullW), UInt32(fullH)),
                flags: 0
            )
            enc.setComputePipelineState(pipelines.makeProxy8Bit)
            enc.setTexture(sourceTexture, index: 0)
            enc.setTexture(sharedTex, index: 1)
            enc.setBytes(&u, length: MemoryLayout<LevelSizeUniforms>.stride, index: 0)
            Self.dispatch2D(encoder: enc, pipeline: pipelines.makeProxy8Bit, width: proxyW, height: proxyH)
            enc.endEncoding()
        }

        return try autoreleasepool {
            guard let proxyCG = readShared8BitTextureToCGImage(sharedTex, colorSpace: pipelines.context.displayP3ColorSpace),
                  let proxy = AlignmentProxy.make(from: proxyCG, maxDimension: maxDimension) else {
                throw FocusStackError.outputEncodingFailed("Failed creating GPU alignment proxy.")
            }
            return AlignmentProxy(
                width: proxy.width,
                height: proxy.height,
                fullWidth: fullW,
                fullHeight: fullH,
                luma: proxy.luma,
                rgb8: proxy.rgb8,
                cgImage: proxy.cgImage
            )
        }
    }

    /// Rasterizes a fused focus-stack master into a CoreAnimation-safe (`<= maxDimension` px)
    /// 8-bit Display P3 premultiplied RGBA `CGImage` for responsive Loupe display, preserving
    /// exact aspect ratio.
    ///
    /// Follows Apple Human Interface Guidelines (`https://developer.apple.com/design/human-interface-guidelines`)
    /// so interactive inspection stays smooth and memory-bounded across queued merges while
    /// `fusedImage` retains every native 16-bit sensor pixel for master export.
    ///
    /// Args:
    ///   source: Full-resolution fused `CGImage` master.
    ///   maxDimension: Maximum allowed width or height in pixels (default `maxDisplayPreviewDimension`, `3_072`).
    ///   colorSpace: Target `CGColorSpace` (Display P3).
    ///
    /// Returns:
    ///   An 8-bit Display P3 premultiplied RGBA `CGImage` capped at `maxDimension`, or `nil` if
    ///   `source` is already `<= maxDimension` and `<= 8` bits per component (or context creation fails).
    private static func makeDisplayPreviewImage(
        from source: CGImage,
        maxDimension: Int = maxDisplayPreviewDimension,
        colorSpace: CGColorSpace
    ) -> CGImage? {
        let srcW = source.width
        let srcH = source.height
        let maxSide = max(srcW, srcH)
        guard maxDimension > 0, srcW > 0, srcH > 0 else {
            return nil
        }
        guard maxSide > maxDimension || source.bitsPerComponent > 8 else {
            return nil
        }

        let (dstW, dstH) = cappedDimensions(width: srcW, height: srcH, maxDimension: maxDimension)
        return autoreleasepool {
            let bitmapInfo = CGBitmapInfo(
                rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            )
            guard let ctx = CGContext(
                data: nil,
                width: dstW,
                height: dstH,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: bitmapInfo.rawValue
            ) else {
                return nil
            }
            ctx.interpolationQuality = .high
            ctx.draw(source, in: CGRect(x: 0, y: 0, width: dstW, height: dstH))
            return ctx.makeImage()
        }
    }

    private static func cappedDimensions(width: Int, height: Int, maxDimension: Int) -> (width: Int, height: Int) {
        let maxSide = max(width, height)
        guard maxDimension > 0, maxSide > maxDimension else {
            return (max(1, width), max(1, height))
        }
        let scale = Double(maxDimension) / Double(maxSide)
        return (
            max(1, min(maxDimension, Int((Double(width) * scale).rounded()))),
            max(1, min(maxDimension, Int((Double(height) * scale).rounded())))
        )
    }

    private func readback8BitPreview(
        from sourceTexture: MTLTexture,
        pipelines: FocusStackMetalPipelines,
        maxDimension: Int = maxDiagnosticOverlayDimension,
        encodeSRGB: Bool = false
    ) async throws -> CGImage {
        let srcW = sourceTexture.width
        let srcH = sourceTexture.height
        let (outW, outH) = Self.cappedDimensions(width: srcW, height: srcH, maxDimension: maxDimension)
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: outW,
            height: outH,
            mipmapped: false
        )
        desc.usage = [.shaderWrite, .shaderRead]
        desc.storageMode = .shared
        guard let sharedTex = pipelines.context.device.makeTexture(descriptor: desc) else {
            throw FocusStackError.metalPipelineError("Unable to allocate 8-bit preview texture.")
        }

        try await encodeAndCommit(queue: pipelines.context.decodeCommandQueue) { cb in
            guard let enc = cb.makeComputeCommandEncoder() else {
                throw FocusStackError.metalPipelineError("Failed creating preview encoder.")
            }
            var u = LevelSizeUniforms(
                levelSize: SIMD2<UInt32>(UInt32(outW), UInt32(outH)),
                coarseSize: SIMD2<UInt32>(UInt32(srcW), UInt32(srcH)),
                flags: encodeSRGB ? 1 : 0
            )
            let pipeline = (outW == srcW && outH == srcH) ? pipelines.finalize8Bit : pipelines.makeProxy8Bit
            enc.setComputePipelineState(pipeline)
            enc.setTexture(sourceTexture, index: 0)
            enc.setTexture(sharedTex, index: 1)
            enc.setBytes(&u, length: MemoryLayout<LevelSizeUniforms>.stride, index: 0)
            Self.dispatch2D(encoder: enc, pipeline: pipeline, width: outW, height: outH)
            enc.endEncoding()
        }

        return try autoreleasepool {
            guard let cg = readShared8BitTextureToCGImage(sharedTex, colorSpace: pipelines.context.displayP3ColorSpace) else {
                throw FocusStackError.outputEncodingFailed("Failed creating 8-bit preview CGImage.")
            }
            return cg
        }
    }

    private func readShared16BitTextureToCGImage(_ texture: MTLTexture, colorSpace: CGColorSpace) -> CGImage? {
        let w = texture.width
        let h = texture.height
        let bytesPerRow = w * 8
        var data = Data(count: bytesPerRow * h)
        data.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            texture.getBytes(
                base,
                bytesPerRow: bytesPerRow,
                from: MTLRegionMake2D(0, 0, w, h),
                mipmapLevel: 0
            )
        }
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let bitmapInfo = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue
        )
        return CGImage(
            width: w,
            height: h,
            bitsPerComponent: 16,
            bitsPerPixel: 64,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    private func readShared8BitTextureToCGImage(_ texture: MTLTexture, colorSpace: CGColorSpace) -> CGImage? {
        let w = texture.width
        let h = texture.height
        let bytesPerRow = w * 4
        var data = Data(count: bytesPerRow * h)
        data.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            texture.getBytes(
                base,
                bytesPerRow: bytesPerRow,
                from: MTLRegionMake2D(0, 0, w, h),
                mipmapLevel: 0
            )
        }
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let bitmapInfo = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        )
        return CGImage(
            width: w,
            height: h,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    private static func dispatch2D(
        encoder: MTLComputeCommandEncoder,
        pipeline: MTLComputePipelineState,
        width: Int,
        height: Int
    ) {
        let w = min(16, max(1, pipeline.threadExecutionWidth))
        let h = min(16, max(1, pipeline.maxTotalThreadsPerThreadgroup / w))
        let tgSize = MTLSize(width: w, height: h, depth: 1)
        let gridSize = MTLSize(width: width, height: height, depth: 1)
        encoder.dispatchThreads(gridSize, threadsPerThreadgroup: tgSize)
    }

    private func encodeAndCommit(
        queue: MTLCommandQueue,
        encode: (MTLCommandBuffer) throws -> Void
    ) async throws {
        guard let commandBuffer = queue.makeCommandBuffer() else {
            throw FocusStackError.metalPipelineError("Failed allocating Metal command buffer.")
        }
        try encode(commandBuffer)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            commandBuffer.addCompletedHandler { cb in
                if cb.status == .error || cb.error != nil {
                    let msg = cb.error?.localizedDescription ?? "Unknown Metal execution error"
                    continuation.resume(throwing: FocusStackError.metalPipelineError(msg))
                } else {
                    continuation.resume()
                }
            }
            commandBuffer.commit()
        }
    }
}
