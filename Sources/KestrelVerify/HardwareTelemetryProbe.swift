import CoreGraphics
import Darwin
import Foundation
import ImageIO
import KestrelCompute
import KestrelCore
import KestrelML
import Metal
import os
import simd

/// Unified Apple Silicon hardware telemetry probe measuring Mach physical memory (`phys_footprint`),
/// BSD process CPU usage (`getrusage`), wall-latency percentiles (`p50`/`p95`/`p99`/`max`),
/// Metal GPU VRAM & hardware command-buffer execution time, and BioCLIP 2.5 Neural Engine placement & throughput.
///
/// Degrades gracefully with explicit `"sandbox (no Metal device)"` labels inside sandboxed CLI environments
/// where `MTLCreateSystemDefaultDevice()` returns `nil`, while executing live GPU and 4-part Core ML ANE
/// benchmarks whenever hardware access is available.
enum HardwareTelemetryProbe {
    private static let latestSummaryStorage = OSAllocatedUnfairLock<String?>(initialState: nil)

    // MARK: - Data Models

    /// Snapshot of cumulative process user and system CPU execution times from `getrusage(RUSAGE_SELF)`.
    struct CPUTimeSnapshot: Sendable, Equatable {
        /// User-space CPU time in milliseconds (`ru_utime`).
        let userMilliseconds: Double
        /// Kernel/system CPU time in milliseconds (`ru_stime`).
        let systemMilliseconds: Double

        /// Combined `user + system` CPU execution time in milliseconds.
        var totalMilliseconds: Double {
            userMilliseconds + systemMilliseconds
        }

        /// Computes elapsed CPU time between `start` and `self`.
        ///
        /// Args:
        ///   start: Baseline `CPUTimeSnapshot` captured prior to a workload.
        ///
        /// Returns:
        ///   Non-negative `CPUTimeSnapshot` delta in milliseconds.
        func delta(since start: CPUTimeSnapshot) -> CPUTimeSnapshot {
            CPUTimeSnapshot(
                userMilliseconds: max(0.0, userMilliseconds - start.userMilliseconds),
                systemMilliseconds: max(0.0, systemMilliseconds - start.systemMilliseconds)
            )
        }
    }

    /// Wall-clock latency distribution summary in milliseconds.
    struct LatencyPercentiles: Sendable, Equatable {
        let count: Int
        let minMS: Double
        let p50MS: Double
        let p95MS: Double
        let p99MS: Double
        let maxMS: Double
        let meanMS: Double
    }

    /// Apple Silicon Metal GPU VRAM and hardware command-buffer execution telemetry.
    struct GPUTelemetryReport: Sendable {
        let isAvailable: Bool
        let deviceName: String
        let statusLabel: String
        let allocatedVRAMMB: Double
        let recommendedMaxVRAMMB: Double
        let fastPreviewUploadMS: Double
        let viewportShaderGPUExecutionMS: Double
    }

    /// Apple Neural Engine (`MLComputePlan` + 4-part BioCLIP 2.5 + Vision coarse scene tagger) telemetry.
    struct ANETelemetryReport: Sendable {
        let isAvailable: Bool
        let statusLabel: String
        let aneOperatorPercent: Double
        let bioCLIPWallMS: Double
        let bioCLIPThroughputPhotosPerSec: Double
        let bioCLIPCPUMS: Double
        let nonWildlifeFastGateWallMS: Double
        let coarseSceneTagsMS: Double
    }

    // MARK: - Summary Storage

    /// Stores the formatted multi-line `[TELEMETRY]` report block for end-of-suite display.
    ///
    /// Args:
    ///   block: Multi-line telemetry report string produced by Check #21.
    static func recordLatestSummaryBlock(_ block: String) {
        latestSummaryStorage.withLock { $0 = block }
    }

    /// Retrieves the most recently recorded multi-line `[TELEMETRY]` summary block, if any.
    ///
    /// Returns:
    ///   Formatted `[TELEMETRY]` block string, or `nil` if Check #21 did not run.
    static func latestSummaryBlock() -> String? {
        latestSummaryStorage.withLock { $0 }
    }

    // MARK: - Mach Memory (`phys_footprint`)

    /// Queries the current process physical memory footprint (`task_vm_info_data_t.phys_footprint`) via Mach `task_info`.
    ///
    /// Returns:
    ///   Current `phys_footprint` in megabytes (`MiB`, `bytes / 1_048_576.0`), or `0.0` if the kernel query fails.
    static func currentPhysicalFootprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { infoPtr in
            infoPtr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0.0 }
        return Double(info.phys_footprint) / 1_048_576.0
    }

    // MARK: - BSD CPU (`getrusage`) & Wall Latency Percentiles

    /// Queries cumulative user and system CPU execution time for the current process via `getrusage(RUSAGE_SELF)`.
    ///
    /// Returns:
    ///   `CPUTimeSnapshot` containing `ru_utime` and `ru_stime` converted to milliseconds.
    static func currentCPUTime() -> CPUTimeSnapshot {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else {
            return CPUTimeSnapshot(userMilliseconds: 0.0, systemMilliseconds: 0.0)
        }
        let userMS = Double(usage.ru_utime.tv_sec) * 1_000.0 + Double(usage.ru_utime.tv_usec) / 1_000.0
        let sysMS = Double(usage.ru_stime.tv_sec) * 1_000.0 + Double(usage.ru_stime.tv_usec) / 1_000.0
        return CPUTimeSnapshot(userMilliseconds: userMS, systemMilliseconds: sysMS)
    }

    /// Converts a `Duration` measured via `ContinuousClock` into fractional milliseconds.
    ///
    /// Args:
    ///   duration: Elapsed `ContinuousClock.Duration`.
    ///
    /// Returns:
    ///   Elapsed time in milliseconds.
    static func milliseconds(from duration: Duration) -> Double {
        let comps = duration.components
        return Double(comps.seconds) * 1_000.0 + Double(comps.attoseconds) / 1_000_000_000_000_000.0
    }

    /// Computes `min`, `p50`, `p95`, `p99`, `max`, and arithmetic `mean` latency in milliseconds
    /// from an array of wall-time samples using linear percentile interpolation.
    ///
    /// Args:
    ///   samplesMS: Raw latency measurements in milliseconds.
    ///
    /// Returns:
    ///   `LatencyPercentiles` summarizing the sample distribution.
    static func computePercentiles(samplesMS: [Double]) -> LatencyPercentiles {
        guard !samplesMS.isEmpty else {
            return LatencyPercentiles(count: 0, minMS: 0, p50MS: 0, p95MS: 0, p99MS: 0, maxMS: 0, meanMS: 0)
        }
        let sorted = samplesMS.sorted()
        let n = sorted.count
        let sum = sorted.reduce(0.0, +)

        func quantile(_ q: Double) -> Double {
            if n == 1 { return sorted[0] }
            let clamped = max(0.0, min(1.0, q))
            let pos = clamped * Double(n - 1)
            let lo = Int(pos.rounded(.down))
            let hi = min(n - 1, lo + 1)
            let frac = pos - Double(lo)
            return sorted[lo] * (1.0 - frac) + sorted[hi] * frac
        }

        return LatencyPercentiles(
            count: n,
            minMS: sorted[0],
            p50MS: quantile(0.50),
            p95MS: quantile(0.95),
            p99MS: quantile(0.99),
            maxMS: sorted[n - 1],
            meanMS: sum / Double(n)
        )
    }

    // MARK: - Live Metal GPU Telemetry Probe

    /// Probes Apple Silicon Metal GPU VRAM budget, Tier 1.5 Unified-Memory `.bgra8Unorm` fast preview upload latency,
    /// and hardware shader execution time `(cmdBuf.gpuEndTime - cmdBuf.gpuStartTime) * 1000.0` for `MetalContext.viewportPipeline`.
    ///
    /// Returns:
    ///   `GPUTelemetryReport` with live measurements when `MTLCreateSystemDefaultDevice()` is available,
    ///   or a graceful `"sandbox (no Metal device)"` report inside sandboxed CLI runs.
    static func probeMetalGPU() async -> GPUTelemetryReport {
        guard let device = MTLCreateSystemDefaultDevice() else {
            return GPUTelemetryReport(
                isAvailable: false,
                deviceName: "unavailable",
                statusLabel: "sandbox (no Metal device)",
                allocatedVRAMMB: 0.0,
                recommendedMaxVRAMMB: 0.0,
                fastPreviewUploadMS: 0.0,
                viewportShaderGPUExecutionMS: 0.0
            )
        }

        do {
            let metalContext = try await MetalContext.createAsync(pixelFormat: .rgba16Float)
            let previewCG = makeStructuredBenchmarkImage(width: 2048, height: 1365)
            let decoder = AppleRAWDecoder()

            // 1. Measure Tier 1.5 zero-copy Unified-Memory .bgra8Unorm fast preview upload latency.
            let clock = ContinuousClock()
            let tUpload0 = clock.now
            let scrubTexture = try decoder.uploadFastPreview(cgImage: previewCG, metalContext: metalContext)
            let uploadMS = milliseconds(from: tUpload0.duration(to: clock.now))

            // 2. Allocate an offscreen 1600x1200 Display P3 .rgba16Float viewport render target and commit
            //    a real render pass through MetalContext.viewportPipeline (with Sobel focus peaking enabled).
            let targetDesc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba16Float,
                width: 1600,
                height: 1200,
                mipmapped: false
            )
            targetDesc.usage = [.renderTarget, .shaderRead]
            targetDesc.storageMode = .private

            guard let renderTarget = metalContext.device.makeTexture(descriptor: targetDesc),
                  let cmdBuf = metalContext.commandQueue.makeCommandBuffer() else {
                let allocMB = Double(device.currentAllocatedSize) / 1_048_576.0
                let recMaxMB = Double(device.recommendedMaxWorkingSetSize) / 1_048_576.0
                return GPUTelemetryReport(
                    isAvailable: true,
                    deviceName: device.name,
                    statusLabel: "\(device.name) (command buffer unavailable)",
                    allocatedVRAMMB: allocMB,
                    recommendedMaxVRAMMB: recMaxMB,
                    fastPreviewUploadMS: uploadMS,
                    viewportShaderGPUExecutionMS: 0.0
                )
            }

            cmdBuf.label = "KestrelVerify.TelemetryViewportPass"
            let rpd = MTLRenderPassDescriptor()
            rpd.colorAttachments[0].texture = renderTarget
            rpd.colorAttachments[0].loadAction = .clear
            rpd.colorAttachments[0].storeAction = .store
            rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0.118, green: 0.118, blue: 0.125, alpha: 1.0)

            guard let encoder = cmdBuf.makeRenderCommandEncoder(descriptor: rpd) else {
                let allocMB = Double(device.currentAllocatedSize) / 1_048_576.0
                let recMaxMB = Double(device.recommendedMaxWorkingSetSize) / 1_048_576.0
                return GPUTelemetryReport(
                    isAvailable: true,
                    deviceName: device.name,
                    statusLabel: "\(device.name) (encoder unavailable)",
                    allocatedVRAMMB: allocMB,
                    recommendedMaxVRAMMB: recMaxMB,
                    fastPreviewUploadMS: uploadMS,
                    viewportShaderGPUExecutionMS: 0.0
                )
            }

            var uniforms = ViewportUniforms(
                scale: SIMD2<Float>(1.0, 0.889),
                pan: .zero,
                exposureEV: 0.2,
                focusPeaking: 0.85,
                texelSize: SIMD2<Float>(
                    1.0 / Float(max(scrubTexture.width, 1)),
                    1.0 / Float(max(scrubTexture.height, 1))
                )
            )
            encoder.setRenderPipelineState(metalContext.viewportPipeline)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<ViewportUniforms>.stride, index: 0)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<ViewportUniforms>.stride, index: 0)
            encoder.setFragmentTexture(scrubTexture.texture, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            encoder.endEncoding()

            let gpuExecMS: Double = await withCheckedContinuation { continuation in
                let submitStart = CFAbsoluteTimeGetCurrent()
                cmdBuf.addCompletedHandler { finished in
                    let hwDeltaSeconds = finished.gpuEndTime - finished.gpuStartTime
                    if hwDeltaSeconds > 0 {
                        continuation.resume(returning: hwDeltaSeconds * 1_000.0)
                    } else {
                        let wallFallbackMS = max(0.0, (CFAbsoluteTimeGetCurrent() - submitStart) * 1_000.0)
                        continuation.resume(returning: wallFallbackMS)
                    }
                }
                cmdBuf.commit()
            }

            // Sample VRAM while scrubTexture and renderTarget remain resident on the device.
            let allocatedMB = Double(device.currentAllocatedSize) / 1_048_576.0
            let recommendedMaxMB = Double(device.recommendedMaxWorkingSetSize) / 1_048_576.0
            _ = (scrubTexture, renderTarget)

            return GPUTelemetryReport(
                isAvailable: true,
                deviceName: device.name,
                statusLabel: String(
                    format: "%@ (VRAM %.1f / %.0f MB, Tier-1.5 .bgra8Unorm upload=%.2f ms, MTLCommandBuffer shader GPU=%.3f ms)",
                    device.name,
                    allocatedMB,
                    recommendedMaxMB,
                    uploadMS,
                    gpuExecMS
                ),
                allocatedVRAMMB: allocatedMB,
                recommendedMaxVRAMMB: recommendedMaxMB,
                fastPreviewUploadMS: uploadMS,
                viewportShaderGPUExecutionMS: gpuExecMS
            )
        } catch {
            return GPUTelemetryReport(
                isAvailable: false,
                deviceName: device.name,
                statusLabel: "GPU probe error: \(error.localizedDescription)",
                allocatedVRAMMB: Double(device.currentAllocatedSize) / 1_048_576.0,
                recommendedMaxVRAMMB: Double(device.recommendedMaxWorkingSetSize) / 1_048_576.0,
                fastPreviewUploadMS: 0.0,
                viewportShaderGPUExecutionMS: 0.0
            )
        }
    }

    // MARK: - Repo & Fixture Path Resolution

    /// Resolves the Kestrel repository root from `#filePath`, avoiding hardcoded machine paths.
    static func resolveRepoRoot() -> URL {
        let sourceURL = URL(fileURLWithPath: #filePath, isDirectory: false)
        // <repoRoot>/Sources/KestrelVerify/HardwareTelemetryProbe.swift
        let derived = sourceURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        if FileManager.default.fileExists(atPath: derived.appendingPathComponent("Package.swift").path) {
            return derived
        }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
    }

    /// Resolves the BioCLIP 2.5 model pack directory from `KESTREL_MODEL_PACK_DIR`, the repo root, or cwd.
    static func resolveModelPackDirectory() -> URL {
        let env = ProcessInfo.processInfo.environment
        if let override = env["KESTREL_MODEL_PACK_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        let repoPack = resolveRepoRoot().appendingPathComponent("dist/model-pack", isDirectory: true)
        if FileManager.default.fileExists(atPath: repoPack.appendingPathComponent("part0.mlmodelc").path) {
            return repoPack
        }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            .appendingPathComponent("dist/model-pack", isDirectory: true)
    }

    /// Resolves an optional real wildlife sample image via `KESTREL_SAMPLE_WILDLIFE_IMAGE` (never hardcoded).
    static func resolveOptionalSampleWildlifeImageURL() -> URL? {
        let env = ProcessInfo.processInfo.environment
        guard let raw = env["KESTREL_SAMPLE_WILDLIFE_IMAGE"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        let url = URL(fileURLWithPath: raw, isDirectory: false)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    // MARK: - Live BioCLIP 2.5 Neural Engine (ANE) Telemetry Probe

    /// Probes 4-part BioCLIP 2.5 Core ML `MLComputePlan` ANE operator placement, full wildlife photo ANE inference
    /// latency (`ms/photo` & `photos/sec`) + CPU overhead (`ms`), 1-crop non-wildlife fast-gate latency (`ms/photo`),
    /// and `LiveSpeciesIDService.extractCoarseSceneTags` latency (`ms`).
    ///
    /// Args:
    ///   modelPackDirectoryPath: Optional override path to the compiled 4-part BioCLIP 2.5 model pack.
    ///
    /// Returns:
    ///   `ANETelemetryReport` with live ANE telemetry when hardware and `dist/model-pack` are accessible,
    ///   or a graceful `"sandbox (no Metal device)"` report inside sandboxed CLI runs.
    static func probeNeuralEngine(
        modelPackDirectoryPath: String? = nil
    ) async -> ANETelemetryReport {
        guard MTLCreateSystemDefaultDevice() != nil else {
            return ANETelemetryReport(
                isAvailable: false,
                statusLabel: "sandbox (no Metal device)",
                aneOperatorPercent: 0.0,
                bioCLIPWallMS: 0.0,
                bioCLIPThroughputPhotosPerSec: 0.0,
                bioCLIPCPUMS: 0.0,
                nonWildlifeFastGateWallMS: 0.0,
                coarseSceneTagsMS: 0.0
            )
        }

        let packURL = modelPackDirectoryPath.map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? resolveModelPackDirectory()
        guard FileManager.default.fileExists(atPath: packURL.appendingPathComponent("part0.mlmodelc").path) else {
            return ANETelemetryReport(
                isAvailable: false,
                statusLabel: "model-pack not present at \(packURL.path)",
                aneOperatorPercent: 0.0,
                bioCLIPWallMS: 0.0,
                bioCLIPThroughputPhotosPerSec: 0.0,
                bioCLIPCPUMS: 0.0,
                nonWildlifeFastGateWallMS: 0.0,
                coarseSceneTagsMS: 0.0
            )
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kestrel-ane-telemetry-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        do {
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            let liveSpecies = LiveSpeciesIDService(
                modelsRootURL: tempDir.appendingPathComponent("models", isDirectory: true),
                cachesRootURL: tempDir.appendingPathComponent("caches", isDirectory: true)
            )

            let status = try await liveSpecies.importLocalModelPack(from: packURL)
            guard case let .ready(_, aneFraction, _) = status else {
                return ANETelemetryReport(
                    isAvailable: false,
                    statusLabel: "pack status not ready (\(status))",
                    aneOperatorPercent: 0.0,
                    bioCLIPWallMS: 0.0,
                    bioCLIPThroughputPhotosPerSec: 0.0,
                    bioCLIPCPUMS: 0.0,
                    nonWildlifeFastGateWallMS: 0.0,
                    coarseSceneTagsMS: 0.0
                )
            }

            let sampleImage: CGImage
            if let sampleURL = resolveOptionalSampleWildlifeImageURL(),
               let src = CGImageSourceCreateWithURL(sampleURL as CFURL, nil),
               let realCG = CGImageSourceCreateImageAtIndex(src, 0, nil) {
                sampleImage = realCG
            } else {
                sampleImage = makeStructuredBenchmarkImage(width: 512, height: 384)
            }

            let asset = PhotoAsset(
                id: "ane-probe-1",
                filename: "ANE_PROBE.ARW",
                origin: .localFile(URL(fileURLWithPath: "/tmp/ANE_PROBE.ARW")),
                metadata: EXIFMetadata(
                    captureDate: Date(timeIntervalSince1970: 1_760_500_000),
                    cameraMake: "SONY",
                    cameraModel: "ILCE-1",
                    focalLengthMM: 600,
                    latitude: 40.0150,
                    longitude: -105.2705,
                    isRAW: true
                )
            )

            // Warm 4-part Core ML ANE pipeline + species bank + coarse Vision scene/human taggers once
            // so steady-state hardware execution is measured.
            _ = try await liveSpecies.identifySpecies(for: asset, preview: sampleImage, neighborAssets: [])
            _ = await liveSpecies.extractCoarseSceneTags(from: sampleImage)

            let clock = ContinuousClock()
            let tCoarse0 = clock.now
            _ = await liveSpecies.extractCoarseSceneTags(from: sampleImage)
            let coarseMS = milliseconds(from: tCoarse0.duration(to: clock.now))

            let cpuBefore = currentCPUTime()
            let tANE0 = clock.now
            _ = try await liveSpecies.identifySpecies(for: asset, preview: sampleImage, neighborAssets: [])
            let bioCLIPWallMS = milliseconds(from: tANE0.duration(to: clock.now))
            let bioCLIPCPUMS = currentCPUTime().delta(since: cpuBefore).totalMilliseconds
            let photosPerSec = 1_000.0 / max(0.001, bioCLIPWallMS)
            let anePct = aneFraction * 100.0

            // Benchmark the 1-crop non-wildlife fast gate using a flat gray placeholder square.
            let nonWildlifePreview = MockKestrelServices.makePlaceholderImage(width: 256, height: 256, gray: 132)
            let nonWildlifeAsset = PhotoAsset(
                id: "ane-probe-nonwildlife",
                filename: "ANE_PROBE_BLANK.JPG",
                origin: .localFile(URL(fileURLWithPath: "/tmp/ANE_PROBE_BLANK.JPG")),
                metadata: EXIFMetadata(isRAW: false)
            )
            let tFastGate0 = clock.now
            _ = try await liveSpecies.identifySpecies(for: nonWildlifeAsset, preview: nonWildlifePreview, neighborAssets: [])
            let nonWildlifeFastGateWallMS = milliseconds(from: tFastGate0.duration(to: clock.now))

            return ANETelemetryReport(
                isAvailable: true,
                statusLabel: String(
                    format: "MLComputePlan=%.1f%% ANE, wildlife=%.1f ms/photo (%.2f photos/sec, CPU=%.1f ms), nonWildlifeFastGate=%.1f ms/photo, coarseSceneTags=%.2f ms",
                    anePct,
                    bioCLIPWallMS,
                    photosPerSec,
                    bioCLIPCPUMS,
                    nonWildlifeFastGateWallMS,
                    coarseMS
                ),
                aneOperatorPercent: anePct,
                bioCLIPWallMS: bioCLIPWallMS,
                bioCLIPThroughputPhotosPerSec: photosPerSec,
                bioCLIPCPUMS: bioCLIPCPUMS,
                nonWildlifeFastGateWallMS: nonWildlifeFastGateWallMS,
                coarseSceneTagsMS: coarseMS
            )
        } catch {
            return ANETelemetryReport(
                isAvailable: false,
                statusLabel: "ANE probe error: \(error.localizedDescription)",
                aneOperatorPercent: 0.0,
                bioCLIPWallMS: 0.0,
                bioCLIPThroughputPhotosPerSec: 0.0,
                bioCLIPCPUMS: 0.0,
                nonWildlifeFastGateWallMS: 0.0,
                coarseSceneTagsMS: 0.0
            )
        }
    }

    // MARK: - Synthetic Benchmark Image Generator

    /// Builds a deterministic Display P3 / sRGB benchmark `CGImage` with multi-frequency edge detail
    /// so Sobel focus-peaking shaders and Vision/Core ML encoders execute realistic texture paths.
    ///
    /// Args:
    ///   width: Pixel width of the generated image.
    ///   height: Pixel height of the generated image.
    ///
    /// Returns:
    ///   Non-empty RGBA8 `CGImage`.
    static func makeStructuredBenchmarkImage(width: Int, height: Int) -> CGImage {
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            let rowBase = y * width * 4
            let bandY = (y / 16) % 2
            let gradY = UInt8((y * 140) / max(1, height))
            for x in 0..<width {
                let idx = rowBase + x * 4
                let checker = ((x / 16) % 2) ^ bandY
                let fine = ((x ^ y) & 7) * 8
                let base: UInt8 = checker == 0 ? 185 : 55
                pixels[idx] = UInt8(min(255, Int(base) + fine))
                pixels[idx + 1] = UInt8(min(255, Int(gradY) + (checker == 0 ? 75 : 25)))
                pixels[idx + 2] = UInt8(min(255, 90 + fine))
                pixels[idx + 3] = 255
            }
        }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        return ctx.makeImage()!
    }
}
