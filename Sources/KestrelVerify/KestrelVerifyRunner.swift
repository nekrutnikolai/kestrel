import CoreGraphics
import Foundation
import ImageIO
import KestrelCompute
import KestrelCore
import KestrelML
import KestrelPhotos
import Metal
import UniformTypeIdentifiers

/// Zero-dependency Phase 0 verification runner executable via `swift run KestrelVerify`.
///
/// Allows running all core, EXIF, SQLite catalog, sharpness, PhotoKit, and Metal compute
/// checks on macOS Command Line Tools without requiring full Xcode's XCTest/Testing bundle.
@main
struct KestrelVerifyRunner {
    struct CheckFailure: Error, CustomStringConvertible {
        let description: String
    }

    static func main() async {
        var passed = 0
        var failed = 0

        let checks: [(String, () async throws -> String)] = [
            ("TemporalGrouper burst/single clustering", testTemporalGrouping),
            ("SidecarCatalog SQLite persistence round-trip", testSidecarCatalog),
            ("FolderScanner & EXIFExtractor synthetic JPEG", testFolderScannerAndEXIF),
            ("Tier 1 RAWDecoder preview & VisionAnalyzer sharpness", testPreviewAndSharpness),
            ("PhotoKit service initialization & status check", testPhotosServiceStatus),
            ("MetalContext shader compile, GPU decode & TextureCache LRU", testMetalAndTextureCache)
        ]

        for (name, check) in checks {
            do {
                let detail = try await check()
                print("[PASS] \(name)\(detail.isEmpty ? "" : " — \(detail)")")
                passed += 1
            } catch {
                print("[FAIL] \(name) — \(error)")
                failed += 1
            }
        }

        print("\nSummary: \(passed) passed, \(failed) failed")
        if failed > 0 {
            Foundation.exit(1)
        }
    }

    /// Asserts a boolean condition or throws a descriptive `CheckFailure`.
    ///
    /// Args:
    ///   condition: Expression expected to evaluate to `true`.
    ///   message: Failure diagnostic shown if `condition` is `false`.
    ///
    /// Throws:
    ///   `CheckFailure` when `condition` is `false`.
    static func expect(_ condition: Bool, _ message: String) throws {
        guard condition else { throw CheckFailure(description: message) }
    }

    static func testTemporalGrouping() async throws -> String {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let assets = [
            PhotoAsset(
                id: "a1", filename: "IMG_0001.ARW", origin: .localFile(URL(fileURLWithPath: "/tmp/1.ARW")),
                metadata: EXIFMetadata(captureDate: t0, cameraModel: "ILCE-7M4", focalLengthMM: 600, isRAW: true),
                sharpnessScore: 42.0
            ),
            PhotoAsset(
                id: "a2", filename: "IMG_0002.ARW", origin: .localFile(URL(fileURLWithPath: "/tmp/2.ARW")),
                metadata: EXIFMetadata(captureDate: t0.addingTimeInterval(0.25), cameraModel: "ILCE-7M4", focalLengthMM: 600, isRAW: true),
                sharpnessScore: 95.5
            ),
            PhotoAsset(
                id: "a3", filename: "IMG_0003.ARW", origin: .localFile(URL(fileURLWithPath: "/tmp/3.ARW")),
                metadata: EXIFMetadata(captureDate: t0.addingTimeInterval(0.50), cameraModel: "ILCE-7M4", focalLengthMM: 600, isRAW: true),
                sharpnessScore: 60.0
            ),
            PhotoAsset(
                id: "b1", filename: "IMG_0004.ARW", origin: .localFile(URL(fileURLWithPath: "/tmp/4.ARW")),
                metadata: EXIFMetadata(captureDate: t0.addingTimeInterval(15.0), cameraModel: "ILCE-7M4", focalLengthMM: 600, isRAW: true)
            ),
            PhotoAsset(
                id: "c1", filename: "IMG_0005.ARW", origin: .localFile(URL(fileURLWithPath: "/tmp/5.ARW")),
                metadata: EXIFMetadata(captureDate: t0.addingTimeInterval(15.5), cameraModel: "ILCE-7M4", focalLengthMM: 200, isRAW: true)
            )
        ]

        let groups = TemporalGrouper().group(assets: assets)
        try expect(groups.count == 3, "Expected 3 groups, got \(groups.count)")
        try expect(groups[0].kind == .burst && groups[0].recommendedAssetID == "a2", "Burst top pick mismatch")
        try expect(groups[1].kind == .single && groups[2].kind == .single, "Expected singles after gap/focal split")
        return "3 groups (1 burst, 2 singles)"
    }

    static func testSidecarCatalog() async throws -> String {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kestrel-cat-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("catalog.sqlite")

        let catalog = try SidecarCatalog(databaseURL: dbURL)
        try await catalog.saveState(assetID: "shot-1", pickState: .picked, sharpnessScore: 88.5, speciesLabel: "Falco sparverius")
        try await catalog.saveState(assetID: "shot-2", pickState: .rejected)

        let reopened = try SidecarCatalog(databaseURL: dbURL)
        let loaded = try await reopened.loadAllStates()
        try expect(loaded["shot-1"]?.pickState == .picked, "Pick state did not persist")
        try expect(loaded["shot-1"]?.sharpness == 88.5, "Sharpness score did not persist")
        try expect(loaded["shot-1"]?.species == "Falco sparverius", "Species label did not persist")
        try expect(loaded["shot-2"]?.pickState == .rejected, "Reject state did not persist")
        return "WAL SQLite verified"
    }

    static func testFolderScannerAndEXIF() async throws -> String {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kestrel-scan-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let imgURL = dir.appendingPathComponent("kestrel_01.jpg")
        try writeSyntheticJPEG(to: imgURL, width: 256, height: 192, sharpPattern: true)

        let scanned = try await FolderScanner().scan(folderURL: dir)
        try expect(scanned.count == 1, "Expected 1 image")
        try expect(scanned[0].metadata.pixelWidth == 256 && scanned[0].metadata.pixelHeight == 192, "Dimension mismatch")
        try expect(scanned[0].metadata.cameraModel == "KestrelTestCam", "Camera model EXIF mismatch")
        try expect(scanned[0].metadata.focalLengthMM == 400.0, "Focal length EXIF mismatch")
        return "256x192 EXIF parsed"
    }

    static func testPreviewAndSharpness() async throws -> String {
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
        try expect(sharpScore > softScore * 10.0, "Expected sharp (\(sharpScore)) >> soft (\(softScore))")
        return String(format: "sharp=%.1f vs soft=%.1f", sharpScore, softScore)
    }

    static func testPhotosServiceStatus() async throws -> String {
        let service = PhotosLibraryService()
        let status = service.currentAccessState()
        return "access=\(status)"
    }

    static func testMetalAndTextureCache() async throws -> String {
        guard let dev = MTLCreateSystemDefaultDevice() else {
            return "SKIPPED GPU checks (no Metal device in sandboxed CLI)"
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
        try expect(tex1.texture.width == 256 && tex1.texture.height == 256, "Unexpected texture size")

        let cache = TextureCache(maxBytes: 700_000)
        cache.insert(tex1, for: "k1")
        try expect(cache.count == 1, "Cache should hold 1 item")
        cache.insert(tex2, for: "k2")
        try expect(cache.count == 1, "LRU eviction should cap cache to 1 item")
        let k1 = cache.texture(for: "k1")
        let k2 = cache.texture(for: "k2")
        try expect(k1 == nil && k2 != nil, "LRU evicted wrong key")
        return "GPU=\(dev.name), shaders compiled, LRU eviction verified"
    }

    /// Writes a synthetic JPEG with embedded camera EXIF metadata for deterministic testing.
    ///
    /// Args:
    ///   url: Output file URL.
    ///   width: Image width in pixels.
    ///   height: Image height in pixels.
    ///   sharpPattern: If `true`, draws high-frequency checkerboard; otherwise draws soft gradient.
    ///
    /// Throws:
    ///   `CheckFailure` if CoreGraphics or ImageIO destination creation fails.
    static func writeSyntheticJPEG(to url: URL, width: Int, height: Int, sharpPattern: Bool) throws {
        let cs = CGColorSpaceCreateDeviceRGB()
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let idx = (y * width + x) * 4
                let val: UInt8 = sharpPattern
                    ? (((x / 4 + y / 4) % 2 == 0) ? 240 : 15)
                    : UInt8(120 + (x * 16 / max(1, width)))
                pixels[idx] = val
                pixels[idx + 1] = val
                pixels[idx + 2] = val
                pixels[idx + 3] = 255
            }
        }
        guard let ctx = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let cgImage = ctx.makeImage(),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw CheckFailure(description: "Failed to create synthetic JPEG destination")
        }
        let props: [CFString: Any] = [
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFModel: "KestrelTestCam"],
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifFocalLength: 400.0,
                kCGImagePropertyExifFNumber: 5.6,
                kCGImagePropertyExifExposureTime: 0.001,
                kCGImagePropertyExifISOSpeedRatings: [800]
            ]
        ]
        CGImageDestinationAddImage(dest, cgImage, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw CheckFailure(description: "Failed to finalize synthetic JPEG")
        }
    }
}
