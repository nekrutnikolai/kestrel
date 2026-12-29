#if canImport(Testing)
import Foundation
import KestrelCompute
import KestrelCore
import KestrelML
import Metal
import Testing

@Suite("KestrelCompute & Vision Pipeline")
struct KestrelComputeTests {
    @Test("Tier 1 preview decode and sharpness estimator rank sharp frame above soft frame")
    func tier1PreviewAndSharpness() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kestrel-sharp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let sharpURL = dir.appendingPathComponent("sharp.jpg")
        let softURL = dir.appendingPathComponent("soft.jpg")
        try writeSyntheticJPEG(to: sharpURL, width: 320, height: 240, sharpPattern: true)
        try writeSyntheticJPEG(to: softURL, width: 320, height: 240, sharpPattern: false)

        let decoder = AppleRAWDecoder()
        let sharpImg = try await decoder.decodePreview(from: sharpURL, maxPixelSize: 320)
        let softImg = try await decoder.decodePreview(from: softURL, maxPixelSize: 320)

        let analyzer = VisionAnalyzer()
        let sharpScore = analyzer.estimateSharpness(of: sharpImg)
        let softScore = analyzer.estimateSharpness(of: softImg)
        #expect(sharpScore > softScore * 10.0)
    }

    @Test("Metal shader compilation, GPU decode, and bounded TextureCache LRU eviction")
    func metalContextAndTextureCache() async throws {
        guard MTLCreateSystemDefaultDevice() != nil else {
            // Headless/sandboxed CI without IOKit GPU access: skip hardware Metal assertions cleanly.
            return
        }

        let context = try MetalContext()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kestrel-metal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let imgURL = dir.appendingPathComponent("gpu_test.jpg")
        try writeSyntheticJPEG(to: imgURL, width: 256, height: 256, sharpPattern: true)

        let decoder = AppleRAWDecoder()
        let tex1 = try await decoder.decodeGPU(from: imgURL, maxDimension: 256, metalContext: context)
        let tex2 = try await decoder.decodeGPU(from: imgURL, maxDimension: 256, metalContext: context)
        #expect(tex1.texture.width == 256)
        #expect(tex1.texture.height == 256)

        // Each 256x256 rgba16Float texture = 524,288 bytes. Budget of 700,000 bytes must keep only 1.
        let cache = TextureCache(maxBytes: 700_000)
        cache.insert(tex1, for: "k1")
        #expect(cache.count == 1)
        cache.insert(tex2, for: "k2")
        #expect(cache.count == 1)
        #expect(cache.texture(for: "k1") == nil)
        #expect(cache.texture(for: "k2") != nil)
    }
}
#endif
