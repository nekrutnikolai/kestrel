#if canImport(Testing)
import Foundation
import KestrelCompute
import KestrelCore
import KestrelML
import Metal
import Testing

@Suite("KestrelCompute & Vision Pipeline")
struct KestrelComputeTests {
    @Test("ViewportUniforms matches 32-byte Metal shader struct layout")
    func uniformABI() {
        #expect(MemoryLayout<ViewportUniforms>.stride == ViewportUniforms.expectedMetalStride)
        #expect(MemoryLayout<ViewportUniforms>.offset(of: \.texelSize) == 24)
    }

    @Test("Tier 1 preview decode and vDSP sharpness estimator rank sharp frame above soft frame")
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

    @Test("Metal async shader compilation, mipmapped GPU decode, and bounded TextureCache LRU eviction")
    func metalContextAndTextureCache() async throws {
        guard MTLCreateSystemDefaultDevice() != nil else { return }

        let context = try await MetalContext.createAsync()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kestrel-metal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let imgURL = dir.appendingPathComponent("gpu_test.jpg")
        try writeSyntheticJPEG(to: imgURL, width: 256, height: 256, sharpPattern: true)

        let decoder = AppleRAWDecoder()
        let tex1 = try await decoder.decodeGPU(from: imgURL, maxDimension: 256, metalContext: context)
        let preview = try await decoder.decodePreview(from: imgURL, maxPixelSize: 128)
        let tex2 = try await decoder.upload(cgImage: preview, metalContext: context)

        #expect(tex1.width == 256)
        #expect(tex1.texture.mipmapLevelCount > 1)

        let cache = TextureCache(maxBytes: 750_000, observeMemoryPressure: false)
        cache.insert(tex1, for: "k1")
        #expect(cache.count == 1)
        cache.insert(tex2, for: "k2")
        #expect(cache.count == 1)
        #expect(cache.texture(for: "k1") == nil)
        #expect(cache.texture(for: "k2") != nil)
    }
}
#endif
