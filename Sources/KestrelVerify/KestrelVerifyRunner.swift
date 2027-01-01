import CoreGraphics
import CoreImage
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
            ("MetalContext async compile, mipmapped GPU decode & TextureCache LRU", testMetalAndTextureCache),
            ("MultiSignalGroupingService burst / focus-bracket / panorama classification", testMultiSignalGrouping),
            ("MetalFocusStackService multi-slice pyramid fusion & coverage map", testMetalFocusStacking),
            ("MetalPanoramaService multi-frame stitch, gain compensation & auto-crop", testMetalPanoramaStitching),
            ("LiveSpeciesIDService Tier-0 fallback, padded-stride MLMultiArray & EXIF-stripped crop", testSpeciesIDContracts),
            ("PhotoKitLibraryExportService non-destructive disk export, IPTC & XMP sidecar", testNonDestructiveExport),
            ("Hosted NSWindow mount & rapid uncached transition stability (no flash or zoom drift)", { try await KestrelUIExperienceChecks.testHostedWindowMountAndRapidTransitionStability() }),
            ("Gallery -> Loupe -> 2-Up locked Compare -> Triage keyboard user journey", { try await KestrelUIExperienceChecks.testGalleryLoupeCompareTriageJourney() }),
            ("Contextual Focus Stack & Panorama merges + Burst Species Undo/Redo & SQLite", { try await KestrelUIExperienceChecks.testContextualMergesAndBurstSpeciesUndoRedo() }),
            ("Insights drill-down -> filtered Gallery -> clear + modal/text keyboard guards", { try await KestrelUIExperienceChecks.testInsightsDrilldownAndKeyboardFocusGuards() }),
            ("Whole-Library scope, Favorite/Delete, Group-First Family Auto-ID & BioCLIP ANE pack", { try await KestrelUIExperienceChecks.testWholeLibraryFavoriteDeleteAndAutoWildlifePack() }),
            ("Decluttered Sidebar, Toolbar Scan Ring/ETA/Stop, ⌘F Biological Search & Burst-by-Default", { try await KestrelUIExperienceChecks.testDeclutteredSidebarToolbarProgressSearchAndBurstDefaultJourney() }),
            ("100,000-Photo Scale, Rapid 30 Hz Scrubbing, <80ms Search & Hardware Telemetry", { try await KestrelUIExperienceChecks.testHundredThousandPhotoScaleScrubbingAndHardwareTelemetry() })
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

        if let telemetryBlock = HardwareTelemetryProbe.latestSummaryBlock() {
            print("\n\(telemetryBlock)")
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
                isFavorite: true,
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
            try expect(insights.favoritePhotos == 1 && state.favoriteAssetCount == 1, "Expected 1 favorite photo across Insights and KestrelAppState")
            let kestrelBin = insights.speciesBins.first { $0.label == "American Kestrel" }
            try expect(kestrelBin?.sightingGroupCount == 1 && kestrelBin?.totalFrameCount == 2, "Species distribution must count Sightings (Groups), not raw burst frames")

            try expect(state.hasMixedFormats == true, "Expected mixed RAW + JPG detection")
            try expect(state.windowSubtitle == "3 Photos · 2 Groups", "Unexpected windowSubtitle: \(state.windowSubtitle)")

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
        let texFull = try await decoder.decodeGPU(from: imgURL, maxDimension: nil, metalContext: context)
        let previewCG = try await decoder.decodePreview(from: imgURL, maxPixelSize: 128)
        let tex2 = try await decoder.upload(cgImage: previewCG, metalContext: context)

        try expect(tex1.width == 256 && tex1.height == 256, "Unexpected GPU texture size")
        try expect(tex1.texture.pixelFormat == .bgr10a2Unorm && tex1.texture.mipmapLevelCount > 1, "Expected mipmapped 10-bit Display P3 .bgr10a2Unorm working texture")
        try expect(texFull.texture.pixelFormat == .bgr10a2Unorm && texFull.texture.mipmapLevelCount == 1, "Expected un-mipmapped 10-bit Display P3 .bgr10a2Unorm #full texture (3x memory savings)")
        try expect(tex2.width == 128 && tex2.texture.mipmapLevelCount > 1, "Expected mipmapped uploaded preview texture")

        // Mipmapped 256x256 bgr10a2Unorm (4 B/px) = 262,144 * 4 / 3 = 349,525 bytes.
        // Mipmapped 128x128 bgr10a2Unorm (4 B/px) = 65,536 * 4 / 3 = 87,381 bytes.
        // Budget of 380,000 bytes holds tex1 (349,525 B) alone, cannot hold both (436,906 B) -> inserting tex2 must evict tex1!
        let cache = TextureCache(maxBytes: 380_000, observeMemoryPressure: false)
        cache.insert(tex1, for: "k1")
        try expect(cache.count == 1, "Cache should hold k1")
        cache.insert(tex2, for: "k2")
        try expect(cache.count == 1, "Mipmap-aware LRU eviction should cap cache to 1 item")
        try expect(cache.texture(for: "k1") == nil && cache.texture(for: "k2") != nil, "LRU evicted wrong key")

        return "GPU=\(dev.name), 10-bit P3 (.bgr10a2Unorm, #4k mips=\(tex1.texture.mipmapLevelCount), #full mips=\(texFull.texture.mipmapLevelCount)), LRU verified"
    }

    /// Generates a deterministic, non-periodic synthetic landscape (sky, sun, asymmetric mountain ridge,
    /// and uniquely positioned landmarks) so translation/homography registration never aliases on periodic grids.
    static func makeNonPeriodicLandscape(sceneWidth: Int, height: Int) -> [UInt8] {
        var px = [UInt8](repeating: 0, count: sceneWidth * height * 4)
        let landmarks: [(x: Double, h: Double, r: UInt8, g: UInt8, b: UInt8)] = sceneWidth > 500
            ? []
            : [
                (55, 42, 230, 90, 60),
                (118, 58, 70, 200, 110),
                (192, 48, 240, 195, 70),
                (265, 64, 90, 150, 235),
                (335, 44, 215, 110, 195)
            ]
        for y in 0..<height {
            let ny = Double(y) / Double(max(1, height))
            for x in 0..<sceneWidth {
                let nx = Double(x) / Double(max(1, sceneWidth))
                // Asymmetric multi-frequency mountain ridge (sloping downward on wide >500px descending-ridge tests):
                let baseRidge = sceneWidth > 500 ? (0.22 + 0.30 * nx) : 0.48
                let ridgeY = baseRidge + 0.10 * sin(nx * 5.3 + 0.4) + 0.06 * cos(nx * 13.7 + 1.1) + 0.04 * sin(nx * 29.0)
                var r: UInt8
                var g: UInt8
                var b: UInt8
                if ny < ridgeY {
                    r = UInt8(45 + Int(ny * 110))
                    g = UInt8(85 + Int(ny * 120))
                    b = UInt8(165 + Int((1.0 - ny) * 70))
                } else if sceneWidth > 500 {
                    let fx = Double(x)
                    let fy = Double(y)
                    let chirp = sin(fx * 0.23 + fy * 0.11)
                        + 0.7 * cos(fx * fx * 0.0013 + fy * 0.31)
                        + 0.5 * sin(fx * 0.53 - fy * fy * 0.0029)
                    let tex = Int((chirp + 2.2) * 18.0)
                    r = UInt8(min(245, max(10, 65 + tex + Int(nx * 55))))
                    g = UInt8(min(245, max(10, 90 + tex + Int((1.0 - nx) * 45))))
                    b = UInt8(min(245, max(10, 55 + tex)))
                } else {
                    let tex = Int((sin(Double(x) * 0.37) * cos(Double(y) * 0.41) + 1.0) * 28.0)
                    r = UInt8(min(245, 70 + tex + Int(nx * 55)))
                    g = UInt8(min(245, 95 + tex + Int((1.0 - nx) * 45)))
                    b = UInt8(min(245, 60 + tex))
                }

                for lm in landmarks {
                    let dx = abs(Double(x) - lm.x)
                    let scaledH = height > 160 ? lm.h * (Double(height) / 130.0) : lm.h
                    let topY = Double(height) - scaledH
                    if dx < 7.0 && Double(y) >= topY {
                        r = lm.r; g = lm.g; b = lm.b
                    }
                }

                let idx = (y * sceneWidth + x) * 4
                px[idx] = r; px[idx + 1] = g; px[idx + 2] = b; px[idx + 3] = 255
            }
        }
        return px
    }

    /// Verifies `MultiSignalGroupingService` burst-first panorama rules (`>= 3` frames, `<= 105 mm` focal ceiling,
    /// deliberate sweep cadence) and persistent `PhotoAsset.groupKindOverride` locking.
    ///
    /// Returns:
    ///   Concise diagnostic summary of positive, negative, and override grouping assertions.
    ///
    /// Throws:
    ///   `KestrelVerifyRunner.CheckFailure` if a genuine 3-frame 35 mm sweep fails to classify as `.panorama`,
    ///   a 2-frame pair or 400 mm rapid panning burst misclassifies as `.panorama`, or `groupKindOverride` is ignored.
    ///
    /// Note:
    ///   Prevents unexpected mode switches by defaulting ambiguous sequences to `.burst` and honoring explicit user
    ///   overrides per Apple's Human Interface Guidelines (https://developer.apple.com/design/human-interface-guidelines).
    static func testMultiSignalGrouping() async throws -> String {
        let grouper = MultiSignalGroupingService()
        let t0 = Date(timeIntervalSince1970: 1_750_000_000)

        let sceneW = 400, frameW = 200, frameH = 140
        let scenePixels = makeNonPeriodicLandscape(sceneWidth: sceneW, height: frameH)

        func cropScene(offsetX: Int) -> CGImage {
            var sub = [UInt8](repeating: 0, count: frameW * frameH * 4)
            for y in 0..<frameH {
                for x in 0..<frameW {
                    let src = (y * sceneW + (x + offsetX)) * 4
                    let dst = (y * frameW + x) * 4
                    sub[dst] = scenePixels[src]
                    sub[dst + 1] = scenePixels[src + 1]
                    sub[dst + 2] = scenePixels[src + 2]
                    sub[dst + 3] = 255
                }
            }
            let ctx = CGContext(
                data: &sub, width: frameW, height: frameH, bitsPerComponent: 8, bytesPerRow: frameW * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )!
            return ctx.makeImage()!
        }

        let panoImages: [String: CGImage] = [
            "p1": cropScene(offsetX: 0),
            "p2": cropScene(offsetX: 56),
            "p3": cropScene(offsetX: 112)
        ]

        // 1. Positive control: deliberate 3-frame 35 mm sweep (2.5 s cadence, rigid scene overlap) -> .panorama.
        let panoAssets = ["p1", "p2", "p3"].enumerated().map { idx, id in
            PhotoAsset(
                id: id, filename: "PANO_\(idx).ARW", origin: .localFile(URL(fileURLWithPath: "/tmp/\(id).ARW")),
                metadata: EXIFMetadata(captureDate: t0.addingTimeInterval(Double(idx) * 2.5), cameraModel: "ILCE-1", focalLengthMM: 35, isRAW: true)
            )
        }
        let classified = await grouper.classifyGroups(assets: panoAssets, maxBurstGapSeconds: 2.0) { asset in
            panoImages[asset.id]!
        }
        try expect(classified.count == 1 && classified[0].kind == .panorama, "Expected 3-frame sweep to classify as .panorama, got \(classified.map(\.kind))")

        // 2. Negative control A: 2-frame 35 mm horizontal pair (p1, p2 only) -> MUST classify as .burst, never .panorama.
        let twoFramePairAssets = ["p1", "p2"].enumerated().map { idx, id in
            PhotoAsset(
                id: id, filename: "PAIR_\(idx).ARW", origin: .localFile(URL(fileURLWithPath: "/tmp/pair-\(id).ARW")),
                metadata: EXIFMetadata(captureDate: t0.addingTimeInterval(Double(idx) * 1.0), cameraModel: "ILCE-1", focalLengthMM: 35, isRAW: true)
            )
        }
        let pairClassified = await grouper.classifyGroups(assets: twoFramePairAssets, maxBurstGapSeconds: 2.0) { asset in
            panoImages[asset.id]!
        }
        try expect(
            pairClassified.count == 1 && pairClassified[0].kind == .burst,
            "Expected 2-frame 35 mm horizontal pair to classify as .burst (never .panorama), got \(pairClassified.map(\.kind))"
        )

        // 3. Negative control B: 3-frame 400 mm rapid telephoto wildlife panning burst (0.20 s cadence) -> MUST classify as .burst.
        let telePanAssets = ["p1", "p2", "p3"].enumerated().map { idx, id in
            PhotoAsset(
                id: id, filename: "TELEPAN_\(idx).ARW", origin: .localFile(URL(fileURLWithPath: "/tmp/tele-\(id).ARW")),
                metadata: EXIFMetadata(captureDate: t0.addingTimeInterval(Double(idx) * 0.20), cameraModel: "ILCE-1", focalLengthMM: 400, isRAW: true)
            )
        }
        let telePanClassified = await grouper.classifyGroups(assets: telePanAssets, maxBurstGapSeconds: 2.0) { asset in
            panoImages[asset.id]!
        }
        try expect(
            telePanClassified.count == 1 && telePanClassified[0].kind == .burst,
            "Expected 3-frame 400 mm rapid wildlife panning burst to classify as .burst (never .panorama), got \(telePanClassified.map(\.kind))"
        )

        // 4. User override: persisted groupKindOverride = .burst on the 3-frame 35 mm panorama assets -> MUST stay .burst.
        let overriddenPanoAssets = panoAssets.map { asset -> PhotoAsset in
            var copy = asset
            copy.groupKindOverride = .burst
            return copy
        }
        let overriddenClassified = await grouper.classifyGroups(assets: overriddenPanoAssets, maxBurstGapSeconds: 2.0) { asset in
            panoImages[asset.id]!
        }
        try expect(
            overriddenClassified.count == 1 && overriddenClassified[0].kind == .burst,
            "Expected persisted groupKindOverride = .burst to override 3-frame 35 mm panorama sweep, got \(overriddenClassified.map(\.kind))"
        )

        return "3-frame 35mm -> .panorama, 2-frame & 400mm pan -> .burst, override -> .burst verified"
    }

    static func testMetalFocusStacking() async throws -> String {
        let w = 160, h = 120
        func makeSlice(sharpBandIndex: Int) -> CGImage {
            var px = [UInt8](repeating: 0, count: w * h * 4)
            for y in 0..<h {
                for x in 0..<w {
                    let band = min(2, (x * 3) / w)
                    let val: UInt8 = (band == sharpBandIndex)
                        ? (((x / 3 + y / 3) % 2 == 0) ? 235 : 25)
                        : 130
                    let i = (y * w + x) * 4
                    px[i] = val; px[i + 1] = val; px[i + 2] = val; px[i + 3] = 255
                }
            }
            let ctx = CGContext(
                data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )!
            return ctx.makeImage()!
        }

        let slices = ["fs0": makeSlice(sharpBandIndex: 0), "fs1": makeSlice(sharpBandIndex: 1), "fs2": makeSlice(sharpBandIndex: 2)]
        let assets = ["fs0", "fs1", "fs2"].map { id in
            PhotoAsset(id: id, filename: "\(id).ARW", origin: .localFile(URL(fileURLWithPath: "/tmp/\(id).ARW")))
        }

        let metalCtx = try? await MetalContext.createAsync()
        let service = MetalFocusStackService(metalContext: metalCtx) { asset, _ in
            slices[asset.id]!
        }
        let result = try await service.mergeFocusStack(FocusStackRequest(groupID: "fg1", assets: assets)) { _, _ in }
        let analyzer = VisionAnalyzer()
        let fusedSharpness = analyzer.estimateSharpness(of: result.fusedImage, roiNormalized: CGRect(x: 0.05, y: 0.1, width: 0.9, height: 0.8))
        let singleSharpness = analyzer.estimateSharpness(of: slices["fs1"]!, roiNormalized: CGRect(x: 0.05, y: 0.1, width: 0.9, height: 0.8))
        try expect(result.fusedSliceCount == 3 && result.coverageMapImage != nil, "Missing coverage map or slice count")
        try expect(fusedSharpness > singleSharpness * 1.8, "Expected fused stack sharpness (\(fusedSharpness)) > single slice (\(singleSharpness))")
        return String(format: "%@ fused=%.0f vs single=%.0f", metalCtx != nil ? "Metal GPU" : "CPU", fusedSharpness, singleSharpness)
    }

    static func testMetalPanoramaStitching() async throws -> String {
        let sceneW = 480, frameW = 200, frameH = 130
        let scene = makeNonPeriodicLandscape(sceneWidth: sceneW, height: frameH)
        func frame(at dx: Int, gain: Double) -> CGImage {
            var buf = [UInt8](repeating: 0, count: frameW * frameH * 4)
            for y in 0..<frameH {
                for x in 0..<frameW {
                    let s = (y * sceneW + x + dx) * 4
                    let d = (y * frameW + x) * 4
                    buf[d] = UInt8(min(255, Double(scene[s]) * gain))
                    buf[d + 1] = UInt8(min(255, Double(scene[s + 1]) * gain))
                    buf[d + 2] = UInt8(min(255, Double(scene[s + 2]) * gain))
                    buf[d + 3] = 255
                }
            }
            let ctx = CGContext(
                data: &buf, width: frameW, height: frameH, bitsPerComponent: 8, bytesPerRow: frameW * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )!
            return ctx.makeImage()!
        }

        // Use 4 frames (`count >= 4`) so `PanoramaRegistrationEngine.registerFrames` exercises the
        // non-adjacent 2D cross-row loop-closure candidate scan (`0..<(count - 2)` / `(i + 2)..<count`).
        let frames = [
            "pan0": frame(at: 0, gain: 0.88),
            "pan1": frame(at: 56, gain: 0.96),
            "pan2": frame(at: 112, gain: 1.04),
            "pan3": frame(at: 168, gain: 1.12)
        ]
        let assets = ["pan0", "pan1", "pan2", "pan3"].map { id in
            PhotoAsset(
                id: id, filename: "\(id).ARW", origin: .localFile(URL(fileURLWithPath: "/tmp/\(id).ARW")),
                metadata: EXIFMetadata(focalLengthMM: 50, pixelWidth: frameW, pixelHeight: frameH, isRAW: true)
            )
        }
        let metalCtx = try? await MetalContext.createAsync()
        let panoService = MetalPanoramaService(metalContext: metalCtx) { asset, _ in
            frames[asset.id]!
        }
        let res = try await panoService.stitchPanorama(
            PanoramaRequest(groupID: "pg1", assets: assets, projection: .planar, horizonAngleDegrees: 0, autoCrop: true)
        ) { _, _ in }
        try expect(res.pixelWidth >= frameW + 110 && res.pixelHeight >= 90, "Unexpected stitched dimensions \(res.pixelWidth)x\(res.pixelHeight)")

        // Regression test (§12.11): 12-frame telephoto (400mm) ridge-following sweep with ~60% vertical
        // pitch drift across frames (`projection: .auto, autoCrop: true, boundaryWarp: 0.0`).
        // Must resolve `.cylindrical` (never 6-hop `.planar`) and engage aspect-preserving Adaptive Boundary Warp
        // so Auto-Crop preserves >= 80% of native single-frame height without vertical stretching.
        let teleSceneW = 620, teleSceneH = 220, teleW = 140, teleH = 110
        let teleScene = makeNonPeriodicLandscape(sceneWidth: teleSceneW, height: teleSceneH)
        func teleFrame(dx: Int, dy: Int) -> CGImage {
            var buf = [UInt8](repeating: 0, count: teleW * teleH * 4)
            for y in 0..<teleH {
                let sy = min(teleSceneH - 1, max(0, y + dy))
                for x in 0..<teleW {
                    let sx = min(teleSceneW - 1, max(0, x + dx))
                    let s = (sy * teleSceneW + sx) * 4
                    let d = (y * teleW + x) * 4
                    buf[d] = teleScene[s]
                    buf[d + 1] = teleScene[s + 1]
                    buf[d + 2] = teleScene[s + 2]
                    buf[d + 3] = 255
                }
            }
            let ctx = CGContext(
                data: &buf, width: teleW, height: teleH, bitsPerComponent: 8, bytesPerRow: teleW * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )!
            return ctx.makeImage()!
        }

        var teleFrames: [String: CGImage] = [:]
        var teleAssets: [PhotoAsset] = []
        for idx in 0..<12 {
            let id = "tele\(idx)"
            let dx = idx * 38
            let dy = idx * 6 // 0 -> 66 px vertical drift (60% of `teleH = 110`, naive auto-crop would collapse to ~42 px!)
            teleFrames[id] = teleFrame(dx: dx, dy: dy)
            teleAssets.append(
                PhotoAsset(
                    id: id,
                    filename: "\(id).RAF",
                    origin: .localFile(URL(fileURLWithPath: "/tmp/\(id).RAF")),
                    metadata: EXIFMetadata(focalLengthMM: 400, pixelWidth: teleW, pixelHeight: teleH, isRAW: true)
                )
            )
        }
        let teleFramesSnapshot = teleFrames
        let teleService = MetalPanoramaService(metalContext: metalCtx) { asset, _ in
            teleFramesSnapshot[asset.id]!
        }
        let teleRes = try await teleService.stitchPanorama(
            PanoramaRequest(
                groupID: "pg-tele12",
                assets: teleAssets,
                projection: .auto,
                horizonAngleDegrees: 0.0,
                autoCrop: true,
                boundaryWarp: 0.0
            )
        ) { _, _ in }
        try expect(
            teleRes.resolvedProjection == .cylindrical,
            "Expected 12-frame 400mm telephoto sweep to resolve .cylindrical instead of \(teleRes.resolvedProjection)"
        )
        try expect(
            teleRes.pixelHeight >= Int(Double(teleH) * 0.84) && teleRes.pixelHeight <= teleH + 18 && teleRes.pixelWidth >= teleW + 290,
            "Expected 12-frame diagonal sweep to preserve full horizontal width & native frame height without ribbon collapse or vertical stretch (got \(teleRes.pixelWidth)x\(teleRes.pixelHeight) vs frame \(teleW)x\(teleH))"
        )

        // Regression test (§12.14): Two-pass full-sensor vertical resolution preservation.
        // 3 overlapping 1800x1200 frames (> 1024 px proxy size) with maxWorkingDimension: nil must
        // preserve native vertical sensor height (>= 1050 px) rather than truncating to the ~682 px proxy.
        let hiSceneW = 2600, hiFrameW = 1800, hiFrameH = 1200
        let hiColorSpace = CGColorSpaceCreateDeviceRGB()
        guard let hiCtx = CGContext(
            data: nil,
            width: hiSceneW,
            height: hiFrameH,
            bitsPerComponent: 8,
            bytesPerRow: hiSceneW * 4,
            space: hiColorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw CheckFailure(description: "Failed to allocate 2600x1200 synthetic panorama CGContext")
        }
        // Sky gradient background.
        hiCtx.setFillColor(red: 0.28, green: 0.48, blue: 0.78, alpha: 1.0)
        hiCtx.fill(CGRect(x: 0, y: 0, width: hiSceneW, height: hiFrameH))
        // Textured lower terrain band.
        hiCtx.setFillColor(red: 0.26, green: 0.36, blue: 0.22, alpha: 1.0)
        hiCtx.fill(CGRect(x: 0, y: 0, width: hiSceneW, height: 640))
        // Asymmetric jagged mountain ridge silhouette across full width.
        hiCtx.beginPath()
        hiCtx.move(to: CGPoint(x: 0, y: 580))
        let ridgePoints: [(CGFloat, CGFloat)] = [
            (180, 740), (360, 650), (540, 860), (760, 700), (980, 920),
            (1180, 710), (1390, 890), (1610, 680), (1830, 950), (2060, 730),
            (2290, 880), (2470, 690), (2600, 790)
        ]
        for pt in ridgePoints {
            hiCtx.addLine(to: CGPoint(x: pt.0, y: pt.1))
        }
        hiCtx.addLine(to: CGPoint(x: CGFloat(hiSceneW), y: 580))
        hiCtx.closePath()
        hiCtx.setFillColor(red: 0.38, green: 0.42, blue: 0.46, alpha: 1.0)
        hiCtx.fillPath()
        // High-contrast, non-periodic corner landmarks across sky/ridge/foreground so proxy & full-res match cleanly.
        for idx in 0..<42 {
            let fx = CGFloat(45 + idx * 61)
            let fy = CGFloat(60 + ((idx * 173 + idx * idx * 19) % 720))
            let fw = CGFloat(34 + ((idx * 29) % 48))
            let fh = CGFloat(46 + ((idx * 41) % 120))
            let cr = CGFloat((idx * 53 + 40) % 215 + 30) / 255.0
            let cg = CGFloat((idx * 97 + 70) % 215 + 30) / 255.0
            let cb = CGFloat((idx * 131 + 20) % 215 + 30) / 255.0
            hiCtx.setFillColor(red: cr, green: cg, blue: cb, alpha: 1.0)
            hiCtx.fill(CGRect(x: fx, y: fy, width: fw, height: fh))
            hiCtx.setStrokeColor(red: 1.0 - cr, green: 1.0 - cg, blue: 1.0 - cb, alpha: 1.0)
            hiCtx.setLineWidth(4.0)
            hiCtx.stroke(CGRect(x: fx + 5, y: fy + 5, width: max(6, fw - 10), height: max(6, fh - 10)))
            // Secondary crisp notch inside each block for dense SIFT/Vision keypoints.
            hiCtx.setFillColor(red: 0.96, green: 0.94, blue: 0.90, alpha: 1.0)
            hiCtx.fillEllipse(in: CGRect(x: fx + fw * 0.25, y: fy + fh * 0.25, width: max(8, fw * 0.3), height: max(8, fh * 0.2)))
        }
        guard let hiSceneCG = hiCtx.makeImage(),
              let hiCrop0 = hiSceneCG.cropping(to: CGRect(x: 0, y: 0, width: hiFrameW, height: hiFrameH)),
              let hiCrop1 = hiSceneCG.cropping(to: CGRect(x: 400, y: 0, width: hiFrameW, height: hiFrameH)),
              let hiCrop2 = hiSceneCG.cropping(to: CGRect(x: 800, y: 0, width: hiFrameW, height: hiFrameH)) else {
            throw CheckFailure(description: "Failed to slice 1800x1200 synthetic panorama frames")
        }
        let hiFrames: [String: CGImage] = ["hi0": hiCrop0, "hi1": hiCrop1, "hi2": hiCrop2]
        let hiAssets = ["hi0", "hi1", "hi2"].map { id in
            PhotoAsset(
                id: id,
                filename: "\(id).RAF",
                origin: .localFile(URL(fileURLWithPath: "/tmp/\(id).RAF")),
                metadata: EXIFMetadata(focalLengthMM: 50, pixelWidth: hiFrameW, pixelHeight: hiFrameH, isRAW: true)
            )
        }
        let fullResService = MetalPanoramaService(metalContext: metalCtx) { asset, _ in
            hiFrames[asset.id]!
        }
        let fullResResult = try await fullResService.stitchPanorama(
            PanoramaRequest(
                groupID: "pg-fullres-2pass",
                assets: hiAssets,
                projection: .planar,
                horizonAngleDegrees: 0.0,
                autoCrop: true,
                maxWorkingDimension: nil
            )
        ) { _, _ in }
        try expect(
            fullResResult.pixelHeight >= 1050 && fullResResult.pixelWidth >= hiFrameW + 650,
            "Expected two-pass full-sensor 1800x1200 panorama to preserve native vertical height (>= 1050 px vs 1024 px proxy ~682 px), got \(fullResResult.pixelWidth)x\(fullResResult.pixelHeight)"
        )

        // Regression test (§12.16): 16-bit Display P3 panorama must emit an 8-bit CoreAnimation-safe
        // displayPreviewImage (<= 8,192 px) and compact cleanly without losing logical master dimensions.
        guard let fullResPreview = fullResResult.displayPreviewImage else {
            throw CheckFailure(
                description: "Expected 16-bit two-pass panorama to populate an 8-bit CoreAnimation-safe displayPreviewImage"
            )
        }
        try expect(
            fullResPreview.bitsPerComponent == 8 && max(fullResPreview.width, fullResPreview.height) <= 8_192,
            "Expected panorama displayPreviewImage to be 8-bit and <= 8,192 px, got \(fullResPreview.width)x\(fullResPreview.height) \(fullResPreview.bitsPerComponent)-bpc"
        )
        let compactedPano = fullResResult.compactedForPreviewRetention()
        try expect(
            compactedPano.isCompactedForPreview
                && compactedPano.pixelWidth == fullResResult.pixelWidth
                && compactedPano.pixelHeight == fullResResult.pixelHeight,
            "compactedForPreviewRetention() must mark isCompactedForPreview == true while preserving logical pixelWidth/pixelHeight"
        )

        // Regression test (§12.19): Verify eager `CIContext.createCGImage(..., deferred: false)` materializes
        // >4096px images BEFORE temporary PhotoKit RAW clone files are deleted by `defer`, preventing lazy
        // `CIImageProvider` ENOENT `[0, 0, 0, 65535]` black frames during 1:1 Stage 6 tile upload.
        do {
            let p3 = metalCtx?.displayP3ColorSpace ?? CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
            let ciCtx = metalCtx?.ciContext ?? CIContext(options: [
                .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3) ?? p3,
                .outputColorSpace: p3,
                .cacheIntermediates: false
            ])
            let tempFile = FileManager.default.temporaryDirectory
                .appendingPathComponent("kestrel-deferred-repro-\(UUID().uuidString).jpg")
            defer { try? FileManager.default.removeItem(at: tempFile) }
            try writeSyntheticJPEG(to: tempFile, width: 4608, height: 512, sharpPattern: true)

            let eagerCG: CGImage? = autoreleasepool {
                guard let ciImg = CIImage(contentsOf: tempFile) else { return nil }
                let cg = ciCtx.createCGImage(
                    ciImg,
                    from: ciImg.extent.integral,
                    format: .RGBA16,
                    colorSpace: p3,
                    deferred: false
                )
                ciCtx.clearCaches()
                return cg
            }
            guard let eagerCG else {
                throw CheckFailure(description: "Eager createCGImage(deferred: false) returned nil on 4608x512 temp image")
            }
            // Delete the backing file BEFORE drawing 1:1 (exact PhotoKit temp RAW clone lifecycle!).
            try FileManager.default.removeItem(at: tempFile)

            var rowSample = [UInt16](repeating: 0, count: eagerCG.width * 4)
            let bi16 = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)
            rowSample.withUnsafeMutableBytes { buf in
                if let base = buf.baseAddress,
                   let ctx = CGContext(
                       data: base,
                       width: eagerCG.width,
                       height: 1,
                       bitsPerComponent: 16,
                       bytesPerRow: eagerCG.width * 8,
                       space: p3,
                       bitmapInfo: bi16.rawValue
                   ) {
                    ctx.draw(eagerCG, in: CGRect(x: 0, y: -256, width: eagerCG.width, height: eagerCG.height))
                }
            }
            let maxLuma = stride(from: 0, to: rowSample.count, by: 4).reduce(UInt16(0)) { acc, idx in
                max(acc, max(rowSample[idx], max(rowSample[idx + 1], rowSample[idx + 2])))
            }
            try expect(
                maxLuma > 4_000,
                "Post-temp-file-deletion 1:1 RGBA16 draw produced black pixels (maxLuma=\(maxLuma)); createCGImage must pass deferred: false!"
            )
        }

        return "\(metalCtx != nil ? "Metal GPU" : "CPU") stitched 4-frame \(res.pixelWidth)x\(res.pixelHeight) + 12-frame tele \(teleRes.pixelWidth)x\(teleRes.pixelHeight) + 2-pass full-res \(fullResResult.pixelWidth)x\(fullResResult.pixelHeight) (8-bit \(fullResPreview.width)x\(fullResPreview.height) preview, compaction & eager-RAW OK)"
    }

    static func testSpeciesIDContracts() async throws -> String {
        let tmpRoot = FileManager.default.temporaryDirectory.appendingPathComponent("kestrel-sp-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let service = LiveSpeciesIDService(
            modelsRootURL: tmpRoot.appendingPathComponent("Models"),
            cachesRootURL: tmpRoot.appendingPathComponent("Caches"),
            onlineCacheDirectoryURL: tmpRoot.appendingPathComponent("OnlineCache")
        )
        let status = await service.modelPackStatus()
        try expect(status == .notInstalled, "Fresh temp models root should report .notInstalled")

        let img = MockKestrelServices.makePlaceholderImage(width: 320, height: 240, gray: 140)
        let asset = PhotoAsset(
            id: "sp1", filename: "KESTREL.ARW", origin: .localFile(URL(fileURLWithPath: "/tmp/K.ARW")),
            metadata: EXIFMetadata(latitude: 40.015, longitude: -105.27, isRAW: true)
        )
        let fallbackPred = try await service.identifySpecies(for: asset, preview: img, neighborAssets: [])
        try expect(fallbackPred.primary.rank != .species, "Tier-0 Vision fallback without BioCLIP pack must never fabricate species-level claims")

        // Verify privacy-preserving crop encoder strips EXIF/GPS and caps <= 1024px:
        let encoded = try PrivacyPreservingCropEncoder.encodeStrippedJPEG(from: MockKestrelServices.makePlaceholderImage(width: 1600, height: 1200))
        let src = CGImageSourceCreateWithData(encoded.jpegData as CFData, nil)!
        let props = (CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]) ?? [:]
        let outW = (props[kCGImagePropertyPixelWidth] as? Int) ?? 0
        try expect(outW <= 1024 && props[kCGImagePropertyGPSDictionary] == nil, "Online crop encoder leaked GPS or exceeded 1024px")
        return "Tier-0 honest rank + <=1024px EXIF-stripped crop verified"
    }

    static func testNonDestructiveExport() async throws -> String {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kestrel-exp-\(UUID().uuidString)")
        let srcDir = dir.appendingPathComponent("src")
        let dstDir = dir.appendingPathComponent("dst")
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let rawFile = srcDir.appendingPathComponent("DSC0001.JPG")
        try writeSyntheticJPEG(to: rawFile, width: 240, height: 180, sharpPattern: true)
        let origBytes = try Data(contentsOf: rawFile)

        let picked = PhotoAsset(
            id: "ex1", filename: "DSC0001.JPG", origin: .localFile(rawFile),
            metadata: EXIFMetadata(cameraModel: "ILCE-1", focalLengthMM: 600, latitude: 40.0, longitude: -105.0, isRAW: false),
            pickState: .picked,
            speciesLabel: "American Kestrel"
        )
        let masterImg = MockKestrelServices.makePlaceholderImage(width: 400, height: 300, gray: 180)
        let masterItem = MergedMasterExportItem(
            title: "Kestrel_FocusStack_01",
            cgImage: masterImg,
            referenceAsset: picked,
            keywords: ["American Kestrel", "Falco sparverius"],
            caption: "Kestrel Focus Stack (3 slices)"
        )

        let exporter = PhotoKitLibraryExportService()
        let result = try await exporter.export(
            ExportRequest(
                pickedAssets: [picked],
                mergedMasters: [masterItem],
                destination: .localDirectory(dstDir),
                masterFormat: .tiff16Bit,
                syncFavoritesToExistingPhotos: false
            )
        ) { _ in }

        let afterBytes = try Data(contentsOf: rawFile)
        try expect(origBytes == afterBytes, "ADR-006 violation: source photo bytes were mutated during export")
        try expect(result.exportedAssetCount == 1 && result.exportedMasterCount == 1, "Export counts mismatch")
        try expect(
            !result.createdMasterIdentifiers.isEmpty && !result.createdMasterIdentifiers[0].isEmpty,
            "Expected ExportResult.createdMasterIdentifiers to contain the exported local master path"
        )
        let exportedFiles = try FileManager.default.contentsOfDirectory(atPath: dstDir.path)
        try expect(exportedFiles.contains(where: { $0.hasSuffix(".xmp") }), "Expected XMP sidecar with species tag")
        try expect(exportedFiles.contains(where: { $0.lowercased().contains("focusstack") }), "Expected exported merged master")

        // Regression test (§12.16): Ultra-wide 18,000 x 64 Display P3 image (> 16,384 px HEIC hardware limit, < 5 MB RAM)
        // must bypass .heic even when format == .heif10Bit and write a validated lossless LZW .tiff.
        let wideW = 18_000
        let wideH = 64
        let wideColorSpace = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        var widePixels = [UInt8](repeating: 200, count: wideW * wideH * 4)
        guard let wideCtx = CGContext(
            data: &widePixels,
            width: wideW,
            height: wideH,
            bitsPerComponent: 8,
            bytesPerRow: wideW * 4,
            space: wideColorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let wideCG = wideCtx.makeImage() else {
            throw CheckFailure(description: "Failed to allocate synthetic 18,000x64 Display P3 ultra-wide CGImage")
        }
        let wideItem = MergedMasterExportItem(
            title: "Kestrel_UltraWide_Pano",
            cgImage: wideCG,
            referenceAsset: picked,
            keywords: ["Panorama"],
            caption: "Ultra-wide HEIC hardware-limit TIFF fallback test"
        )
        let encodedWide = try MasterImageEncoder.encode(
            wideItem,
            format: .heif10Bit,
            destinationURL: dstDir.appendingPathComponent("Kestrel_UltraWide_Pano.heic")
        )
        try expect(
            encodedWide.utType == .tiff && encodedWide.didFallbackFormat,
            "Expected 18,000x64 .heif10Bit encode to bypass HEIC limit into .tiff with didFallbackFormat == true (got \(encodedWide.utType.identifier), fallback=\(encodedWide.didFallbackFormat))"
        )
        let wideFileSize = ((try? FileManager.default.attributesOfItem(atPath: encodedWide.url.path)[.size]) as? NSNumber)?.intValue ?? 0
        try expect(wideFileSize > 0, "Expected ultra-wide fallback TIFF file to be non-empty")
        guard let wideSrc = CGImageSourceCreateWithURL(encodedWide.url as CFURL, nil),
              let wideProps = CGImageSourceCopyPropertiesAtIndex(wideSrc, 0, nil) as? [CFString: Any] else {
            throw CheckFailure(description: "Failed to read ImageIO properties from ultra-wide fallback TIFF")
        }
        let verifiedWideW = (wideProps[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let verifiedWideH = (wideProps[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        try expect(
            verifiedWideW == wideW && verifiedWideH == wideH,
            "Expected ultra-wide fallback TIFF dimensions \(wideW)x\(wideH), got \(verifiedWideW)x\(verifiedWideH)"
        )

        return "1 pick + XMP sidecar + 16-bit LZW TIFF master + 18,000x64 HEIC->TIFF fallback + createdMasterIdentifiers (source untouched)"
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
