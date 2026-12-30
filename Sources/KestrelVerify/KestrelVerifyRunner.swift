import CoreGraphics
import Foundation
import ImageIO
import KestrelCompute
import KestrelCore
import KestrelML
import KestrelPhotos
import KestrelUI
import Metal
import UniformTypeIdentifiers
import simd

/// Zero-dependency verification suite executable via `swift run KestrelVerify`.
///
/// Exercises core models, EXIF edge cases, WAL SQLite nullable updates, bounded folder scanning,
/// Accelerate `vDSP` sharpness ranking, `ViewportUniforms` Metal ABI layout, `KestrelAppState`
/// state-machine invariants, aspect-ratio pan/zoom clamping, and Apple Silicon Metal mipmapped GPU decoding.
@main
struct KestrelVerifyRunner {
    struct CheckFailure: Error, CustomStringConvertible {
        let description: String
    }

    static func main() async {
        var passed = 0
        var failed = 0

        let checks: [(String, () async throws -> String)] = [
            ("TemporalGrouper unranked vs ranked crown invariant", testTemporalGrouping),
            ("SidecarCatalog WAL persistence, batch IN query & nullable clear", testSidecarCatalog),
            ("EXIFExtractor subsec padding, timezone offset, portrait swap & stale GPS", testEXIFEdgeCases),
            ("FolderScanner collision-safe hashing & Task cancellation", testFolderScannerAndCancellation),
            ("ViewportUniforms 32-byte Metal C-struct ABI layout parity", testViewportUniformsABI),
            ("Tier 1 RAWDecoder preview & Accelerate vDSP sharpness ranking", testPreviewAndSharpness),
            ("PhotoKit service lazy non-blocking initialization", testPhotosServiceStatus),
            ("KestrelAppState zero-blocking init, stale-texture clear & true 1:1 zoom math", testAppStateMachineAndZoomMath),
            ("MetalContext async compile, mipmapped GPU decode & TextureCache LRU", testMetalAndTextureCache)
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

        // 1. Unranked burst: recommendedAssetID MUST be nil (no fake crown on frame #1).
        let unranked = [
            PhotoAsset(
                id: "u1", filename: "IMG_0001.ARW", origin: .localFile(URL(fileURLWithPath: "/tmp/u1.ARW")),
                metadata: EXIFMetadata(captureDate: t0, cameraModel: "ILCE-1", focalLengthMM: 600, isRAW: true)
            ),
            PhotoAsset(
                id: "u2", filename: "IMG_0002.ARW", origin: .localFile(URL(fileURLWithPath: "/tmp/u2.ARW")),
                metadata: EXIFMetadata(captureDate: t0.addingTimeInterval(0.1), cameraModel: "ILCE-1", focalLengthMM: 600, isRAW: true)
            )
        ]
        let unrankedGroups = TemporalGrouper().group(assets: unranked)
        try expect(unrankedGroups.count == 1 && unrankedGroups[0].kind == .burst, "Expected 1 unranked burst")
        try expect(unrankedGroups[0].recommendedAssetID == nil, "Unranked burst must not crown frame #1")
        try expect(unrankedGroups[0].primaryAssetID == "u1", "primaryAssetID should still select first frame")

        // 2. Ranked burst + gap/focal splits.
        let ranked = [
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
                metadata: EXIFMetadata(captureDate: t0.addingTimeInterval(15.0), cameraModel: "ILCE-7M4", focalLengthMM: 600, isRAW: true),
                sharpnessScore: 80.0
            ),
            PhotoAsset(
                id: "c1", filename: "IMG_0005.ARW", origin: .localFile(URL(fileURLWithPath: "/tmp/5.ARW")),
                metadata: EXIFMetadata(captureDate: t0.addingTimeInterval(15.5), cameraModel: "ILCE-7M4", focalLengthMM: 200, isRAW: true)
            )
        ]

        let groups = TemporalGrouper().group(assets: ranked)
        try expect(groups.count == 3, "Expected 3 groups, got \(groups.count)")
        try expect(groups[0].kind == .burst && groups[0].recommendedAssetID == "a2", "Burst top pick mismatch")
        try expect(groups[1].kind == .single && groups[1].recommendedAssetID == nil, "Singles should not carry burst crown")
        try expect(groups[2].kind == .single, "Focal change should split group")
        return "unranked=nil, ranked=a2, 3 groups"
    }

    static func testSidecarCatalog() async throws -> String {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kestrel-cat-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("catalog.sqlite")

        let catalog = try SidecarCatalog(databaseURL: dbURL)
        try await catalog.saveState(assetID: "shot-1", pickState: .picked, sharpnessScore: 88.5, speciesLabel: "Falco sparverius")
        try await catalog.saveState(assetID: "shot-2", pickState: .rejected, sharpnessScore: 12.0, speciesLabel: "Buteo jamaicensis")

        // Partial update preserving nullable fields when nil is passed to convenience overload:
        try await catalog.saveState(assetID: "shot-1", pickState: .undecided)
        let subset = try await catalog.loadStates(for: ["shot-1"])
        try expect(subset.count == 1, "Batch IN query should only load requested IDs")
        try expect(subset["shot-1"]?.pickState == .undecided, "Pick state update failed")
        try expect(subset["shot-1"]?.speciesLabel == "Falco sparverius", "Unchanged species was lost")

        // Explicit nullable clear (.set(nil)) must clear species_label to NULL while keeping sharpness:
        try await catalog.saveState(
            assetID: "shot-1",
            pickState: .picked,
            sharpnessUpdate: .unchanged,
            speciesUpdate: .set(nil)
        )

        let reopened = try SidecarCatalog(databaseURL: dbURL)
        let loaded = try await reopened.loadAllStates()
        try expect(loaded["shot-1"]?.pickState == .picked, "Pick state did not persist")
        try expect(loaded["shot-1"]?.sharpnessScore == 88.5, "Sharpness score did not persist")
        try expect(loaded["shot-1"]?.speciesLabel == nil, "Explicit .set(nil) failed to clear species_label")
        try expect(loaded["shot-2"]?.pickState == .rejected, "Reject state did not persist")
        return "WAL + batch IN + nullable clear verified"
    }

    static func testEXIFEdgeCases() async throws -> String {
        // 1. Space-padded subseconds + explicit +02:00 timezone offset:
        let parsed = EXIFExtractor.parseEXIFDate("2026:05:14 06:30:10", subsec: "45   ", offsetString: "+02:00")
        let expectedUTC = EXIFExtractor.parseEXIFDate("2026:05:14 04:30:10", subsec: "45", offsetString: "Z")
        try expect(parsed != nil && expectedUTC != nil, "Failed to parse EXIF date with offset")
        try expect(abs(parsed!.timeIntervalSince(expectedUTC!)) < 0.0001, "Timezone or space-padded subsec mismatch")

        // 2. Portrait orientation (6 = 90° CW) dimension swap + stale GPS fix (>24h drift):
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kestrel-exif-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let portraitURL = dir.appendingPathComponent("portrait_kestrel.jpg")
        try writeSyntheticJPEG(
            to: portraitURL,
            width: 300,
            height: 200,
            sharpPattern: true,
            orientation: 6,
            exifDate: "2026:05:14 09:00:00",
            subsec: "80 ",
            gpsDate: "2026:05:10",
            gpsTime: "09:00:00"
        )

        let meta = EXIFExtractor.extract(from: portraitURL)
        try expect(meta.pixelWidth == 200 && meta.pixelHeight == 300, "Portrait orientation 6 failed to swap 300x200 -> 200x300 (got \(String(describing: meta.pixelWidth))x\(String(describing: meta.pixelHeight)))")
        try expect(meta.hasLikelyStaleGPSFix == true, "Expected stale GPS fix (>24h) to be detected")
        return "subsec+TZ, 200x300 swap & stale GPS verified"
    }

    static func testFolderScannerAndCancellation() async throws -> String {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kestrel-scan-\(UUID().uuidString)")
        let cardA = dir.appendingPathComponent("CardA")
        let cardB = dir.appendingPathComponent("CardB")
        try FileManager.default.createDirectory(at: cardA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cardB, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Two distinct shots sharing identical filename "DSC00001.JPG" across two cards:
        let fileA = cardA.appendingPathComponent("DSC00001.JPG")
        let fileB = cardB.appendingPathComponent("DSC00001.JPG")
        try writeSyntheticJPEG(to: fileA, width: 128, height: 96, sharpPattern: true)
        try writeSyntheticJPEG(to: fileB, width: 160, height: 120, sharpPattern: false)

        let scanned = try await FolderScanner(maxConcurrentFiles: 4).scan(folderURL: dir)
        try expect(scanned.count == 2, "Expected 2 scanned assets")
        try expect(scanned[0].id != scanned[1].id, "Identical filenames with distinct contents collided on ID")

        // Pre-cancelled task must throw CancellationError:
        let cancelledTask = Task {
            try await FolderScanner().scan(folderURL: dir)
        }
        cancelledTask.cancel()
        var caughtCancel = false
        do {
            _ = try await cancelledTask.value
        } catch is CancellationError {
            caughtCancel = true
        }
        try expect(caughtCancel, "Cancelled FolderScanner task should throw CancellationError")
        return "distinct content IDs & cancellation verified"
    }

    static func testViewportUniformsABI() async throws -> String {
        let stride = MemoryLayout<ViewportUniforms>.stride
        let size = MemoryLayout<ViewportUniforms>.size
        try expect(stride == ViewportUniforms.expectedMetalStride && size == 32, "Expected 32-byte stride/size, got \(stride)/\(size)")
        try expect(MemoryLayout<ViewportUniforms>.offset(of: \.scale) == 0, "scale offset != 0")
        try expect(MemoryLayout<ViewportUniforms>.offset(of: \.pan) == 8, "pan offset != 8")
        try expect(MemoryLayout<ViewportUniforms>.offset(of: \.exposureEV) == 16, "exposureEV offset != 16")
        try expect(MemoryLayout<ViewportUniforms>.offset(of: \.focusPeaking) == 20, "focusPeaking offset != 20")
        try expect(MemoryLayout<ViewportUniforms>.offset(of: \.texelSize) == 24, "texelSize offset != 24")
        return "32-byte Swift/MSL parity verified"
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
        return String(format: "vDSP sharp=%.1f vs soft=%.2f", sharpScore, softScore)
    }

    static func testPhotosServiceStatus() async throws -> String {
        let t0 = CFAbsoluteTimeGetCurrent()
        let service = PhotosLibraryService()
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1_000.0
        try expect(elapsedMs < 25.0, "PhotosLibraryService.init took \(elapsedMs) ms (should be lazy)")
        let status = service.currentAccessState()
        if status.canRead {
            let tAlbums = CFAbsoluteTimeGetCurrent()
            let albums = try await service.fetchAlbums()
            let albumsMs = (CFAbsoluteTimeGetCurrent() - tAlbums) * 1_000.0
            try expect(albumsMs < 500.0, "fetchAlbums took \(albumsMs) ms (expected O(1) estimatedAssetCount)")
            if let target = albums.first(where: { $0.title == "RAW" }) ?? albums.first {
                let tAssets = CFAbsoluteTimeGetCurrent()
                let assets = try await service.fetchAssets(inAlbumID: target.id, limit: 250)
                let assetsMs = (CFAbsoluteTimeGetCurrent() - tAssets) * 1_000.0
                let groups = TemporalGrouper().group(assets: assets)
                return String(
                    format: "init=%.2fms, %d albums in %.1fms, \"%@\" %d photos (%d groups) in %.1fms",
                    elapsedMs, albums.count, albumsMs, target.title, assets.count, groups.count, assetsMs
                )
            }
            return String(format: "init=%.2fms, %d albums in %.1fms", elapsedMs, albums.count, albumsMs)
        }
        return String(format: "init=%.2fms, access=%@ (grant Photos in Kestrel.app to run live library benchmark)", elapsedMs, "\(status)")
    }

    static func testAppStateMachineAndZoomMath() async throws -> String {
        let result: String = try await MainActor.run {
            let t0 = CFAbsoluteTimeGetCurrent()
            let state = KestrelAppState()
            let initMs = (CFAbsoluteTimeGetCurrent() - t0) * 1_000.0
            try expect(initMs < 25.0, "KestrelAppState.init blocked main actor for \(initMs) ms")
            try expect(!state.isBootstrapped && state.activeFrame == nil, "State should defer heavy init to bootstrap()")
            try expect(state.showInspector == false, "Canvas-first launch must collapse inspector by default")

            // Populate 3 synthetic assets across 2 groups and verify true 1:1 zoom, cross-group roll-over, insights & subtitle:
            state.viewportDrawableSize = CGSize(width: 1500, height: 1000)
            let a1 = PhotoAsset(
                id: "s1", filename: "K1.ARW", origin: .localFile(URL(fileURLWithPath: "/tmp/nonexistent1.ARW")),
                metadata: EXIFMetadata(cameraModel: "ILCE-1", lensModel: "FE 600mm", focalLengthMM: 600, pixelWidth: 6000, pixelHeight: 4000, latitude: 40.015, longitude: -105.27, isRAW: true),
                speciesLabel: "American Kestrel"
            )
            let a2 = PhotoAsset(
                id: "s2", filename: "K2.ARW", origin: .localFile(URL(fileURLWithPath: "/tmp/nonexistent2.ARW")),
                metadata: EXIFMetadata(cameraModel: "ILCE-1", lensModel: "FE 600mm", focalLengthMM: 600, pixelWidth: 2000, pixelHeight: 3000, isRAW: true),
                speciesLabel: "American Kestrel"
            )
            let a3 = PhotoAsset(
                id: "s3", filename: "K3.JPG", origin: .localFile(URL(fileURLWithPath: "/tmp/nonexistent3.JPG")),
                metadata: EXIFMetadata(cameraModel: "ILCE-1", lensModel: "FE 90mm", focalLengthMM: 90, pixelWidth: 4000, pixelHeight: 3000, isRAW: false),
                pickState: .picked,
                speciesLabel: "Osprey"
            )
            state.assets = [a1, a2, a3]
            state.groups = [
                PhotoGroup(id: "g1", kind: .burst, assetIDs: ["s1", "s2"]),
                PhotoGroup(id: "g2", kind: .single, assetIDs: ["s3"])
            ]
            state.selectedGroupID = "g1"
            state.selectedAssetID = "s1"

            // Verify ShootInsightsAggregator counts species by Sightings (1 burst of 2 frames = 1 sighting, not 2):
            let insights = state.currentInsightsSnapshot
            try expect(insights.hasValidGeotags && insights.mapClusters.count == 1, "Expected 1 map cluster")
            let kestrelBin = insights.speciesBins.first { $0.label == "American Kestrel" }
            try expect(kestrelBin?.sightingGroupCount == 1 && kestrelBin?.totalFrameCount == 2, "Species distribution must count Sightings (Groups), not raw burst frames")

            try expect(state.hasMixedFormats == true, "Expected mixed RAW + JPG detection")
            try expect(state.windowSubtitle == "1 Picked · 3 Photos · 2 Groups", "Unexpected windowSubtitle: \(state.windowSubtitle)")

            let z100 = state.true100PercentZoomScale()
            try expect(abs(z100 - 4.0) < 0.01, "Expected 6000px in 1500px drawable to have 4.0x 1:1 zoom, got \(z100)")

            // Simulate switching to s2 and verify stale activeFrameAssetID is immediately cleared (C-1):
            state.activeFrameAssetID = "s1"
            state.selectAsset(id: "s2")
            try expect(state.activeFrame == nil && state.activeFrameAssetID == nil, "selectAsset left stale frame from s1")

            // Verify portrait fitScale in landscape 1500x1000 viewport:
            let fitPortrait = state.currentAspectFitScale()
            try expect(abs(fitPortrait.x - (2.0 / 3.0) / 1.5) < 0.001 && abs(fitPortrait.y - 1.0) < 0.001, "Portrait fitScale mismatch: \(fitPortrait)")

            // Verify continuous cross-group right-arrow advance rolls from end of g1 ("s2") into g2 ("s3") and syncs selectedGroupID:
            state.selectAdjacentAsset(offset: 1)
            try expect(state.selectedAssetID == "s3" && state.selectedGroupID == "g2", "Cross-group advance failed (\(String(describing: state.selectedAssetID)), \(String(describing: state.selectedGroupID)))")
            state.selectAdjacentGroup(offset: -1)
            try expect(state.selectedGroupID == "g1" && state.selectedAssetID == "s1", "Group step-back failed")

            return String(format: "init=%.2fms, 1:1=4.0x, cross-group & stale-clear OK", initMs)
        }
        return result
    }

    static func testMetalAndTextureCache() async throws -> String {
        guard let dev = MTLCreateSystemDefaultDevice() else {
            return "SKIPPED GPU checks (no Metal device in sandboxed CLI)"
        }

        let context = try await MetalContext.createAsync()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kestrel-metal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let imgURL = dir.appendingPathComponent("gpu_test.jpg")
        try writeSyntheticJPEG(to: imgURL, width: 256, height: 256, sharpPattern: true)

        let decoder = AppleRAWDecoder()
        let tex1 = try await decoder.decodeGPU(from: imgURL, maxDimension: 256, metalContext: context)
        let previewCG = try await decoder.decodePreview(from: imgURL, maxPixelSize: 128)
        let tex2 = try await decoder.upload(cgImage: previewCG, metalContext: context)

        try expect(tex1.width == 256 && tex1.height == 256, "Unexpected GPU texture size")
        try expect(tex1.texture.mipmapLevelCount > 1, "Expected mipmapped GPU texture")
        try expect(tex2.width == 128 && tex2.texture.mipmapLevelCount > 1, "Expected mipmapped uploaded preview texture")

        // Mipmapped 256x256 rgba16Float = 524,288 * 4 / 3 = 699,050 bytes.
        // Mipmapped 128x128 rgba16Float = 131,072 * 4 / 3 = 174,762 bytes.
        // Budget of 750,000 bytes cannot hold both (873,812 bytes) -> inserting tex2 must evict tex1!
        let cache = TextureCache(maxBytes: 750_000, observeMemoryPressure: false)
        cache.insert(tex1, for: "k1")
        try expect(cache.count == 1, "Cache should hold k1")
        cache.insert(tex2, for: "k2")
        try expect(cache.count == 1, "Mipmap-aware LRU eviction should cap cache to 1 item")
        try expect(cache.texture(for: "k1") == nil && cache.texture(for: "k2") != nil, "LRU evicted wrong key")

        return "GPU=\(dev.name), mipmaps=\(tex1.texture.mipmapLevelCount), LRU verified"
    }

    /// Writes a synthetic JPEG with configurable EXIF orientation, timestamp, subseconds, and GPS fix date.
    static func writeSyntheticJPEG(
        to url: URL,
        width: Int,
        height: Int,
        sharpPattern: Bool,
        orientation: Int = 1,
        exifDate: String = "2026:05:14 08:15:30",
        subsec: String = "25",
        gpsDate: String? = nil,
        gpsTime: String? = nil
    ) throws {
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

        var props: [CFString: Any] = [
            kCGImagePropertyOrientation: orientation,
            kCGImagePropertyTIFFDictionary: [
                kCGImagePropertyTIFFModel: "KestrelTestCam",
                kCGImagePropertyTIFFOrientation: orientation
            ],
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifDateTimeOriginal: exifDate,
                kCGImagePropertyExifSubsecTimeOriginal: subsec,
                kCGImagePropertyExifFocalLength: 400.0,
                kCGImagePropertyExifFNumber: 5.6,
                kCGImagePropertyExifExposureTime: 0.001,
                kCGImagePropertyExifISOSpeedRatings: [800]
            ]
        ]
        if let gpsDate, let gpsTime {
            props[kCGImagePropertyGPSDictionary] = [
                kCGImagePropertyGPSLatitude: 40.0150,
                kCGImagePropertyGPSLatitudeRef: "N",
                kCGImagePropertyGPSLongitude: 105.2705,
                kCGImagePropertyGPSLongitudeRef: "W",
                kCGImagePropertyGPSDateStamp: gpsDate,
                kCGImagePropertyGPSTimeStamp: gpsTime
            ]
        }

        CGImageDestinationAddImage(dest, cgImage, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw CheckFailure(description: "Failed to finalize synthetic JPEG")
        }
    }
}
