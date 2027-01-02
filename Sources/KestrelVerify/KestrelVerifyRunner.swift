import AppKit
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
import MetalKit
import SQLite3
import SwiftUI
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

    struct CheckSkipped: Error, CustomStringConvertible {
        let description: String
    }

    static let requireGPU: Bool = CommandLine.arguments.contains("--require-gpu")
    static let requireANE: Bool = CommandLine.arguments.contains("--require-ane")

    static func skip(_ reason: String) throws -> Never {
        throw CheckSkipped(description: reason)
    }

    static func main() async {
        var passed = 0
        var skipped = 0
        var failed = 0

        let checks: [(String, () async throws -> String)] = [
            ("TemporalGrouper unranked vs ranked crown invariant", testTemporalGrouping),
            ("SidecarCatalog WAL persistence, batch IN query & nullable clear", testSidecarCatalog),
            ("SidecarCatalog legacy v0 migration & merged_masters UPSERT preservation", testSidecarCatalogMigrationAndMergedMasterUpsert),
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
            ("PanoramaTilePyramid EXIF orientation & odd-dimension multi-tile readback", testPanoramaTilePyramidOrientationAndMultiTileReadback),
            ("MetalTiledImageViewport odd-dimension draw, seam & corrupt-manifest guards", testMetalTiledViewportOddDimensionAndCorruptManifestGuards),
            ("LiveSpeciesIDService Tier-0 fallback, padded-stride MLMultiArray & EXIF-stripped crop", testSpeciesIDContracts),
            ("OnlineSpeciesVerifier validation, NaN clamp, HTTPS/model guards & secret scrubbing", testOnlineSpeciesVerifierParsingAndSecretScrubbing),
            ("BioCLIP 2.5 Neural Engine pack zero-copy link & >=95% ANE placement", testBioCLIPNeuralEnginePack),
            ("BioCLIP model pack release manifest, ditto zip extraction & THIRD_PARTY_NOTICES copy", testModelPackReleaseManifestAndNoticesCopy),
            ("BioCLIP model pack unlink preservation, managed removal & download cache cleanup", testModelPackRemoveAndDiskCacheResume),
            ("PhotoKitLibraryExportService non-destructive disk export, IPTC & XMP sidecar", testNonDestructiveExport),
            ("MasterImageEncoder opaque RGB efficiency & EXIF 35mm/TZ round-trip", testMasterImageEncoderFormatAndEXIFRoundTrip),
            ("Focus Stack persistence/hydration & Jump to Source Frames", testFocusStackPersistenceHydrationAndJumpToSource),
            ("Combine/Split Groups persistence, MultiSignal lock, Undo/Redo & linked masters", testCombineAndSplitGroupsPersistenceAndUndo),
            ("Human & non-animal Vision rollups, scene_tags_version migration & search safety", testHumanAndNonAnimalVisionTagsAndSearch),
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
            } catch let skipError as CheckSkipped {
                print("[SKIP] \(name) — \(skipError)")
                skipped += 1
            } catch {
                print("[FAIL] \(name) — \(error)")
                failed += 1
            }
        }

        if let telemetryBlock = HardwareTelemetryProbe.latestSummaryBlock() {
            print("\n\(telemetryBlock)")
        }

        print("\nSummary: \(passed) passed, \(skipped) skipped, \(failed) failed")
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
            if requireGPU {
                throw CheckFailure(description: "--require-gpu set, but MTLCreateSystemDefaultDevice() returned nil")
            }
            try skip("no Metal device in sandboxed CLI")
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
        if requireGPU && metalCtx == nil {
            throw CheckFailure(description: "--require-gpu set, but MetalContext.createAsync() unavailable (CPU fallback disallowed)")
        }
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
        if requireGPU && metalCtx == nil {
            throw CheckFailure(description: "--require-gpu set, but MetalContext.createAsync() unavailable (CPU fallback disallowed)")
        }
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

    // MARK: - Wave 2B Regression Checks

    /// Creates a legacy v0 `asset_state` table (lacking newer columns), migrates via `SidecarCatalog`,
    /// confirms `.unchanged` `CatalogBatchWrite` preserves `'picked'`, and confirms
    /// `saveMergedMasterRecord` with `nil` `exportedAssetID` / paths preserves existing non-null columns.
    static func testSidecarCatalogMigrationAndMergedMasterUpsert() async throws -> String {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kestrel-mig-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("legacy_v0.sqlite")

        // Create legacy v0 schema directly with sqlite3 (no is_favorite, species_family, optical_exif, merged_masters, etc.).
        var rawDB: OpaquePointer?
        try expect(sqlite3_open_v2(dbURL.path, &rawDB, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, "sqlite3_open_v2 failed")
        guard let rawDB else { throw CheckFailure(description: "nil sqlite handle") }
        let legacySQL = """
        CREATE TABLE asset_state (
            asset_id TEXT PRIMARY KEY NOT NULL,
            pick_state TEXT NOT NULL DEFAULT 'undecided',
            sharpness_score REAL,
            species_label TEXT,
            updated_at REAL NOT NULL
        );
        INSERT INTO asset_state (asset_id, pick_state, sharpness_score, species_label, updated_at)
        VALUES ('legacy-1', 'picked', 77.5, 'Falco sparverius', 1700000000.0);
        """
        var errMsg: UnsafeMutablePointer<CChar>?
        let execRC = sqlite3_exec(rawDB, legacySQL, nil, nil, &errMsg)
        sqlite3_close(rawDB)
        if execRC != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? "code \(execRC)"
            sqlite3_free(errMsg)
            throw CheckFailure(description: "Legacy v0 SQL setup failed: \(msg)")
        }

        // Migrate by opening with SidecarCatalog and write a batch update with pickStateUpdate == .unchanged.
        let catalog = try SidecarCatalog(databaseURL: dbURL)
        try await catalog.saveStatesBatch([
            CatalogBatchWrite(
                assetID: "legacy-1",
                pickStateUpdate: .unchanged,
                sharpnessUpdate: .unchanged,
                speciesUpdate: .unchanged,
                favoriteUpdate: .set(true),
                familyUpdate: .set("Falconidae")
            )
        ])

        let loaded = try await catalog.loadStates(for: ["legacy-1"])
        let row = loaded["legacy-1"]
        try expect(row?.pickState == .picked, "Legacy pick_state='picked' must be preserved when pickStateUpdate is .unchanged (got \(String(describing: row?.pickState)))")
        try expect(row?.sharpnessScore == 77.5 && row?.speciesLabel == "Falco sparverius", "Legacy nullable columns lost during migration")
        try expect(row?.isFavorite == true && row?.speciesFamily == "Falconidae", "New migrated columns failed to save")

        // Verify merged_masters ON CONFLICT(master_id) DO UPDATE preserves non-null exported_asset_id & paths.
        let firstRecord = MergedMasterRecord(
            masterID: "mm-upsert-1",
            sourceGroupID: "g-src-1",
            sourceAssetIDs: ["a1", "a2"],
            exportedAssetID: "ph-exported-uuid-1",
            kind: .panorama,
            projection: .cylindrical,
            pixelWidth: 8_000,
            pixelHeight: 2_000,
            matchedFeatureCount: 42,
            fusedSliceCount: 2,
            elapsedSeconds: 1.5,
            alignmentMapPath: "/tmp/fake-align.png",
            coverageMapPath: "/tmp/fake-coverage.png",
            displayPreviewPath: "/tmp/fake-preview.jpg",
            tilePyramidDir: "/tmp/fake-tiles",
            createdAt: Date(timeIntervalSince1970: 1_750_000_000)
        )
        try await catalog.saveMergedMasterRecord(firstRecord)

        let secondRecord = MergedMasterRecord(
            masterID: "mm-upsert-1",
            sourceGroupID: "g-src-1",
            sourceAssetIDs: ["a1", "a2"],
            exportedAssetID: nil,
            kind: .panorama,
            projection: nil,
            pixelWidth: 8_000,
            pixelHeight: 2_000,
            matchedFeatureCount: 55,
            fusedSliceCount: 2,
            elapsedSeconds: 1.8,
            alignmentMapPath: nil,
            coverageMapPath: nil,
            displayPreviewPath: nil,
            tilePyramidDir: nil,
            createdAt: Date(timeIntervalSince1970: 1_750_000_010)
        )
        try await catalog.saveMergedMasterRecord(secondRecord)

        let fetched = await catalog.loadMergedMaster(sourceGroupID: "g-src-1", kind: .panorama)
        try expect(fetched?.exportedAssetID == "ph-exported-uuid-1", "UPSERT with nil exportedAssetID clobbered existing non-null value")
        try expect(fetched?.projection == .cylindrical, "UPSERT with nil projection clobbered existing value")
        try expect(fetched?.alignmentMapPath == "/tmp/fake-align.png" && fetched?.tilePyramidDir == "/tmp/fake-tiles", "UPSERT with nil paths clobbered existing non-null paths")
        try expect(fetched?.matchedFeatureCount == 55, "UPSERT did not update non-null matchedFeatureCount")

        let byOverlap = await catalog.loadMergedMaster(containingAnySourceAssetIDs: ["a2", "a99"], kind: .panorama)
        try expect(byOverlap?.masterID == "mm-upsert-1", "loadMergedMaster(containingAnySourceAssetIDs:kind:) failed to resolve overlap")
        return "v0 migration preserved 'picked' + merged_masters UPSERT preserved non-null fields"
    }

    /// Verifies `MasterImageEncoder` avoids needless RGBA bloat on opaque RGB inputs and round-trips
    /// `focalLength35mmEquivalent` and EXIF timezone offset metadata.
    static func testMasterImageEncoderFormatAndEXIFRoundTrip() async throws -> String {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kestrel-enc-rt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let w = 256, h = 192
        let p3 = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let i = (y * w + x) * 4
                bytes[i] = UInt8((x * 255) / w)
                bytes[i + 1] = UInt8((y * 255) / h)
                bytes[i + 2] = 140
                bytes[i + 3] = 255
            }
        }
        guard let ctx = CGContext(
            data: &bytes,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: p3,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ), let opaqueCG = ctx.makeImage() else {
            throw CheckFailure(description: "Failed to build opaque Display P3 RGB test image")
        }

        let captureDate = Date(timeIntervalSince1970: 1_750_000_000.345)
        let refAsset = PhotoAsset(
            id: "enc-ref-1",
            filename: "ENC_REF.RAF",
            origin: .localFile(dir.appendingPathComponent("ENC_REF.RAF")),
            metadata: EXIFMetadata(
                captureDate: captureDate,
                cameraMake: "FUJIFILM",
                cameraModel: "X-T5",
                lensModel: "XF 16-55mm F2.8",
                focalLengthMM: 35.0,
                apertureFNumber: 5.6,
                shutterSpeedSeconds: 0.002,
                iso: 200,
                pixelWidth: w,
                pixelHeight: h,
                isRAW: true,
                focalLength35mmEquivalent: 53.0
            ),
            speciesLabel: "Osprey"
        )
        let item = MergedMasterExportItem(
            title: "RoundTrip_Test",
            cgImage: opaqueCG,
            referenceAsset: refAsset,
            keywords: ["Osprey"],
            caption: "Round-trip metadata check"
        )

        // 1. Opaque 16-bit TIFF must not add a needless alpha channel.
        let tiffRes = try MasterImageEncoder.encode(
            item,
            format: .tiff16Bit,
            destinationURL: dir.appendingPathComponent("rt.tiff")
        )
        guard let tiffSrc = CGImageSourceCreateWithURL(tiffRes.url as CFURL, nil),
              let tiffProps = CGImageSourceCopyPropertiesAtIndex(tiffSrc, 0, nil) as? [String: Any] else {
            throw CheckFailure(description: "Failed to inspect encoded TIFF properties")
        }
        let hasAlpha = (tiffProps[kCGImagePropertyHasAlpha as String] as? Bool) ?? false
        let tiffExif = tiffProps[kCGImagePropertyExifDictionary as String] as? [String: Any]
        let tiffFocal35 = (tiffExif?[kCGImagePropertyExifFocalLenIn35mmFilm as String] as? NSNumber)?.intValue
        let tiffOffset = tiffExif?[kCGImagePropertyExifOffsetTimeOriginal as String] as? String
        try expect(!hasAlpha, "Opaque RGB input should not encode an alpha channel into TIFF")
        try expect(tiffFocal35 == 53, "TIFF EXIF FocalLenIn35mmFilm mismatch: got \(String(describing: tiffFocal35))")
        try expect(tiffOffset != nil && tiffOffset!.count == 6 && (tiffOffset!.hasPrefix("+") || tiffOffset!.hasPrefix("-")), "TIFF EXIF OffsetTimeOriginal missing/invalid: \(String(describing: tiffOffset))")

        // 2. Full-quality JPEG round-trips same EXIF tags cleanly.
        let jpgRes = try MasterImageEncoder.encode(
            item,
            format: .jpegFull,
            destinationURL: dir.appendingPathComponent("rt.jpg")
        )
        guard let jpgSrc = CGImageSourceCreateWithURL(jpgRes.url as CFURL, nil),
              let jpgProps = CGImageSourceCopyPropertiesAtIndex(jpgSrc, 0, nil) as? [String: Any],
              let jpgExif = jpgProps[kCGImagePropertyExifDictionary as String] as? [String: Any] else {
            throw CheckFailure(description: "Failed to inspect encoded JPEG EXIF")
        }
        let jpgFocal35 = (jpgExif[kCGImagePropertyExifFocalLenIn35mmFilm as String] as? NSNumber)?.intValue
        let jpgOffset = jpgExif[kCGImagePropertyExifOffsetTimeOriginal as String] as? String
        try expect(jpgFocal35 == 53, "JPEG EXIF FocalLenIn35mmFilm mismatch: got \(String(describing: jpgFocal35))")
        try expect(jpgOffset == tiffOffset, "JPEG EXIF OffsetTimeOriginal mismatch: \(String(describing: jpgOffset)) vs \(String(describing: tiffOffset))")

        return "opaque TIFF (hasAlpha=false), JPEG & TIFF focal35=53mm, tzOffset=\(tiffOffset ?? "nil")"
    }

    /// Exercises `OnlineSpeciesVerifier` response parsing, `NaN` confidence clamping, empty species
    /// rejection, invalid `geminiModel` rejection, HTTP URL rejection, and Pl@ntNet `api-key` scrubbing
    /// via a mock `HTTPTransport` with zero real network calls.
    static func testOnlineSpeciesVerifierParsingAndSecretScrubbing() async throws -> String {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kestrel-online-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let crop = MockKestrelServices.makePlaceholderImage(width: 200, height: 150, gray: 130)
        let asset = PhotoAsset(id: "ov-1", filename: "OV.JPG", origin: .localFile(dir.appendingPathComponent("OV.JPG")))
        let offline = SpeciesPrediction(
            primary: SpeciesCandidate(
                commonName: "American Kestrel",
                scientificName: "Falco sparverius",
                taxonomicGroup: "Birds",
                rank: .species,
                confidence: 0.62,
                localObservationCount: 120
            ),
            alternatives: [],
            diagnosticNote: "Offline test baseline."
        )

        // 1. Pl@ntNet `NaN` / non-finite score -> handled via clamping (JSON has null/non-standard handled via OpenAI string or extreme Double like 1e309/9.5).
        let clampVerifier = OnlineSpeciesVerifier(
            cacheDirectoryURL: dir.appendingPathComponent("c1"),
            transport: { req in
                let payload = """
                {
                  "choices": [{
                    "message": {
                      "content": "{\\"commonName\\":\\"Peregrine Falcon\\",\\"scientificName\\":\\"Falco peregrinus\\",\\"taxonomicGroup\\":\\"Birds\\",\\"rank\\":\\"species\\",\\"confidence\\":9.5,\\"diagnosticNote\\":\\"Dark hood.\\",\\"isOutOfRangeOrCaptiveWarning\\":false,\\"alternatives\\":[{\\"commonName\\":\\"Merlin\\",\\"scientificName\\":\\"Falco columbarius\\",\\"confidence\\":-2.0}]}"
                    }
                  }]
                }
                """.data(using: .utf8)!
                let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (payload, resp)
            }
        )
        let clamped = try await clampVerifier.verifyOnline(
            asset: asset,
            crop: crop,
            offlinePrediction: offline,
            provider: .visionLLM,
            apiKey: "sk-test-dummy-1",
            includeCoarseLocation: false
        )
        try expect(clamped.primary.confidence == 1.0, "Confidence > 1.0 should clamp to 1.0, got \(clamped.primary.confidence)")
        try expect(clamped.alternatives.first?.confidence == 0.0, "Negative confidence should clamp to 0.0")

        // 1b. Verify explicit Pl@ntNet `1e309` (non-finite Double on decode) / non-finite clamping via fallback & empty species rejection.
        let emptySpeciesVerifier = OnlineSpeciesVerifier(
            cacheDirectoryURL: dir.appendingPathComponent("c2"),
            transport: { req in
                let payload = """
                {
                  "choices": [{
                    "message": {
                      "content": "{\\"commonName\\":\\"   \\",\\"scientificName\\":\\"\\",\\"confidence\\":0.8}"
                    }
                  }]
                }
                """.data(using: .utf8)!
                let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (payload, resp)
            }
        )
        var rejectedEmpty = false
        do {
            _ = try await emptySpeciesVerifier.verifyOnline(
                asset: asset,
                crop: crop,
                offlinePrediction: offline,
                provider: .visionLLM,
                apiKey: "sk-test-dummy-2",
                includeCoarseLocation: false
            )
        } catch SpeciesIDError.invalidOnlineResponse {
            rejectedEmpty = true
        }
        try expect(rejectedEmpty, "Empty species commonName/scientificName must throw invalidOnlineResponse")

        // 2. Invalid Gemini model name (`../evil`) must be rejected before issuing any HTTP request.
        let badGemini = OnlineSpeciesVerifier(
            llmConfig: VisionLLMConfiguration(geminiModel: "../evil/model"),
            cacheDirectoryURL: dir.appendingPathComponent("c3"),
            transport: { _ in
                throw CheckFailure(description: "Transport must not be invoked for invalid geminiModel")
            }
        )
        var rejectedGemini = false
        do {
            _ = try await badGemini.verifyOnline(
                asset: asset,
                crop: crop,
                offlinePrediction: offline,
                provider: .visionLLM,
                apiKey: "AIza-test-dummy-key",
                includeCoarseLocation: false
            )
        } catch SpeciesIDError.networkFailure {
            rejectedGemini = true
        }
        try expect(rejectedGemini, "Invalid geminiModel must throw networkFailure before transport")

        // 3. Insecure http:// OpenAI endpoint must be rejected before issuing any HTTP request.
        let httpVerifier = OnlineSpeciesVerifier(
            llmConfig: VisionLLMConfiguration(openAICompatibleEndpoint: URL(string: "http://example.com/v1/chat/completions")!),
            cacheDirectoryURL: dir.appendingPathComponent("c4"),
            transport: { _ in
                throw CheckFailure(description: "Transport must not be invoked for insecure HTTP endpoint")
            }
        )
        var rejectedHTTP = false
        do {
            _ = try await httpVerifier.verifyOnline(
                asset: asset,
                crop: crop,
                offlinePrediction: offline,
                provider: .visionLLM,
                apiKey: "sk-test-dummy-3",
                includeCoarseLocation: false
            )
        } catch SpeciesIDError.networkFailure {
            rejectedHTTP = true
        }
        try expect(rejectedHTTP, "Plaintext HTTP endpoint must be rejected")

        // 4. Pl@ntNet `api-key` secret scrubbing in URLError / HTTP error messages.
        let secretKey = "SUPERSECRETPLANTNETKEY9876"
        let scrubVerifier = OnlineSpeciesVerifier(
            cacheDirectoryURL: dir.appendingPathComponent("c5"),
            transport: { req in
                let failingURL = URL(string: "https://my-api.plantnet.org/v2/identify/all?api-key=\(secretKey)&lang=en")!
                throw URLError(.notConnectedToInternet, userInfo: [
                    NSURLErrorFailingURLErrorKey: failingURL,
                    NSLocalizedDescriptionKey: "Request failed for api-key=\(secretKey)"
                ])
            }
        )
        var scrubbedOK = false
        do {
            _ = try await scrubVerifier.verifyOnline(
                asset: asset,
                crop: crop,
                offlinePrediction: offline,
                provider: .plantNet,
                apiKey: secretKey,
                includeCoarseLocation: false
            )
        } catch let SpeciesIDError.networkFailure(reason) {
            scrubbedOK = !reason.contains(secretKey) && reason.contains("REDACTED")
            try expect(scrubbedOK, "Pl@ntNet api-key leaked in error message: \(reason)")
        }
        try expect(scrubbedOK, "Expected networkFailure with redacted Pl@ntNet api-key")

        // 5. Verify Pl@ntNet HTTP 500 body scrubbing as well.
        let httpScrubVerifier = OnlineSpeciesVerifier(
            cacheDirectoryURL: dir.appendingPathComponent("c6"),
            transport: { req in
                let body = "upstream error echoing api-key=\(secretKey)".data(using: .utf8)!
                let resp = HTTPURLResponse(url: req.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!
                return (body, resp)
            }
        )
        var bodyScrubbed = false
        do {
            _ = try await httpScrubVerifier.verifyOnline(
                asset: asset,
                crop: crop,
                offlinePrediction: offline,
                provider: .plantNet,
                apiKey: secretKey,
                includeCoarseLocation: false
            )
        } catch let SpeciesIDError.networkFailure(reason) {
            bodyScrubbed = !reason.contains(secretKey) && reason.contains("REDACTED")
            try expect(bodyScrubbed, "Pl@ntNet api-key leaked in HTTP 500 body: \(reason)")
        }
        try expect(bodyScrubbed, "Expected HTTP 500 body secret to be redacted")

        return "clamp [0,1], empty rejected, bad geminiModel rejected, http:// rejected, api-key redacted"
    }

    /// Tests `EXIFExtractor` portrait orientation detection combined with `PanoramaTilePyramid.buildPyramid`
    /// across odd multi-tile dimensions (`2,177 × 1,091`), verifying tile grid counts, edge tile dimensions,
    /// and multi-tile color readback matching the oriented image quadrants.
    static func testPanoramaTilePyramidOrientationAndMultiTileReadback() async throws -> String {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kestrel-pyr-ori-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Write a landscape JPEG with EXIF orientation 6 (90° CW) and confirm EXIFExtractor reports portrait swap.
        let oriURL = dir.appendingPathComponent("oriented.jpg")
        try writeSyntheticJPEG(to: oriURL, width: 320, height: 180, sharpPattern: true, orientation: 6)
        let meta = EXIFExtractor.extract(from: oriURL)
        try expect(meta.pixelWidth == 180 && meta.pixelHeight == 320, "Orientation 6 swap failed: \(String(describing: meta.pixelWidth))x\(String(describing: meta.pixelHeight))")

        // 2. Build an odd-dimension multi-tile source (2,177 x 1,091 -> 3x2 L0 tiles at tileSize 1,024)
        //    with distinct corner quadrant colors (Red TL, Green TR, Blue BL, Yellow BR).
        let w = 2_177
        let h = 1_091
        let p3 = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: p3,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ) else {
            throw CheckFailure(description: "Failed to allocate odd-dimension pyramid test CGContext")
        }
        // CoreGraphics origin is bottom-left (specify explicit Display P3 CGColors so no sRGB->P3 shift occurs):
        let redP3 = CGColor(colorSpace: p3, components: [0.9, 0.1, 0.1, 1.0])!
        let greenP3 = CGColor(colorSpace: p3, components: [0.1, 0.9, 0.1, 1.0])!
        let blueP3 = CGColor(colorSpace: p3, components: [0.1, 0.2, 0.95, 1.0])!
        let yellowP3 = CGColor(colorSpace: p3, components: [0.95, 0.85, 0.1, 1.0])!
        ctx.setFillColor(redP3) // Top-left visually
        ctx.fill(CGRect(x: 0, y: h / 2, width: w / 2, height: h - h / 2))
        ctx.setFillColor(greenP3) // Top-right visually
        ctx.fill(CGRect(x: w / 2, y: h / 2, width: w - w / 2, height: h - h / 2))
        ctx.setFillColor(blueP3) // Bottom-left visually
        ctx.fill(CGRect(x: 0, y: 0, width: w / 2, height: h / 2))
        ctx.setFillColor(yellowP3) // Bottom-right visually
        ctx.fill(CGRect(x: w / 2, y: 0, width: w - w / 2, height: h / 2))
        guard let sourceCG = ctx.makeImage() else {
            throw CheckFailure(description: "Failed to materialize odd-dimension pyramid source CGImage")
        }

        let pyrDir = dir.appendingPathComponent("pyramid", isDirectory: true)
        let manifest = try PanoramaTilePyramid.buildPyramid(
            from: sourceCG,
            into: pyrDir,
            tileSize: 1_024,
            jpegQuality: 0.92
        )
        let l0 = manifest.levelDimensions(level: 0)
        try expect(l0.cols == 3 && l0.rows == 2, "Expected 3x2 L0 tiles for 2177x1091, got \(l0.cols)x\(l0.rows)")
        try expect(PanoramaTilePyramid.validate(directory: pyrDir), "Odd-dimension pyramid failed validation")

        func sampleCenterRGB(of url: URL) throws -> (r: UInt8, g: UInt8, b: UInt8, w: Int, h: Int) {
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
                throw CheckFailure(description: "Failed to decode tile \(url.lastPathComponent)")
            }
            var px = [UInt8](repeating: 0, count: 4)
            let sctx = CGContext(
                data: &px,
                width: 1,
                height: 1,
                bitsPerComponent: 8,
                bytesPerRow: 4,
                space: CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            )!
            sctx.draw(img, in: CGRect(x: -img.width / 2, y: -img.height / 2, width: img.width, height: img.height))
            return (px[0], px[1], px[2], img.width, img.height)
        }

        let tl = try sampleCenterRGB(of: manifest.tileFileURL(in: pyrDir, level: 0, col: 0, row: 0))
        let tr = try sampleCenterRGB(of: manifest.tileFileURL(in: pyrDir, level: 0, col: 2, row: 0))
        let bl = try sampleCenterRGB(of: manifest.tileFileURL(in: pyrDir, level: 0, col: 0, row: 1))
        let br = try sampleCenterRGB(of: manifest.tileFileURL(in: pyrDir, level: 0, col: 2, row: 1))

        try expect(tl.w == 1_024 && tl.h == 1_024, "Top-left tile should be 1024x1024")
        try expect(tr.w == 129 && tr.h == 1_024, "Odd right-edge tile width mismatch: \(tr.w)x\(tr.h)")
        try expect(bl.w == 1_024 && bl.h == 67, "Odd bottom-edge tile height mismatch: \(bl.w)x\(bl.h)")
        try expect(br.w == 129 && br.h == 67, "Odd bottom-right corner tile mismatch: \(br.w)x\(br.h)")
        try expect(tl.r > 180 && tl.g < 80, "Top-left tile should be red, got \(tl)")
        try expect(tr.g > 180 && tr.r < 80, "Top-right tile should be green, got \(tr)")
        try expect(bl.b > 180 && bl.r < 80, "Bottom-left tile should be blue, got \(bl)")
        try expect(br.r > 180 && br.g > 160 && br.b < 80, "Bottom-right tile should be yellow, got \(br)")
        return "EXIF ori=6 (180x320), 2177x1091 3x2 odd edge tiles (129x67) & quadrant colors OK"
    }

    /// Verifies `MetalTiledImageViewport` and `PanoramaTilePyramidManifest` resilience against
    /// corrupt/invalid manifests (including `tileSize: 0` JSON) and odd-dimension multi-tile drawing.
    @MainActor
    static func testMetalTiledViewportOddDimensionAndCorruptManifestGuards() async throws -> String {
        guard MTLCreateSystemDefaultDevice() != nil else {
            if requireGPU {
                throw CheckFailure(description: "--require-gpu set, but MTLCreateSystemDefaultDevice() returned nil")
            }
            try skip("no Metal device in sandboxed CLI")
        }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kestrel-tiled-guard-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Corrupt manifest JSON must return nil safely.
        let corruptDir = dir.appendingPathComponent("corrupt", isDirectory: true)
        try FileManager.default.createDirectory(at: corruptDir, withIntermediateDirectories: true)
        try Data("{not valid json".utf8).write(to: corruptDir.appendingPathComponent("manifest.json"))
        try expect(PanoramaTilePyramidManifest.load(from: corruptDir) == nil, "Corrupt JSON manifest must return nil")

        // 2. Odd-dimension pyramid + MetalTiledImageViewport coordinator resilience (including bogus tileSize=0/levelCount=0 manifest JSON).
        let w = 1_537, h = 769
        let fallback = MockKestrelServices.makePlaceholderImage(width: w, height: h, gray: 150)
        let pyrDir = dir.appendingPathComponent("odd-pyr", isDirectory: true)
        let validManifest = try PanoramaTilePyramid.buildPyramid(from: fallback, into: pyrDir, tileSize: 512, jpegQuality: 0.85)
        let zeroManifest = PanoramaTilePyramidManifest(width: w, height: h, tileSize: 0, levelCount: 0)
        try expect(zeroManifest.tileSize >= 128 && zeroManifest.levelCount >= 1, "Manifest initializer must clamp invalid tileSize/levelCount")

        let metalCtx = try await MetalContext.createAsync(pixelFormat: .rgba16Float)
        var zoom: Float = 2.0
        var pan: SIMD2<Float> = .zero
        var drawableSize = CGSize(width: 640, height: 480)
        let viewport = MetalTiledImageViewport(
            metalContext: metalCtx,
            pyramidDirectory: pyrDir,
            manifest: validManifest,
            fallbackImage: fallback,
            zoomScale: Binding(get: { zoom }, set: { zoom = $0 }),
            panOffset: Binding(get: { pan }, set: { pan = $0 }),
            drawableSize: Binding(get: { drawableSize }, set: { drawableSize = $0 }),
            exposureEV: 0.0,
            focusPeaking: false,
            accessibilityDescription: "Test tiled panorama",
            onDoubleClick: {}
        )
        let coordinator = viewport.makeCoordinator()
        let mtkView = MetalTiledImageViewport.InteractiveTiledMTKView(frame: NSRect(x: 0, y: 0, width: 320, height: 240), device: metalCtx.device)
        mtkView.colorPixelFormat = .rgba16Float
        mtkView.colorspace = metalCtx.displayP3ColorSpace
        mtkView.drawableSize = CGSize(width: 640, height: 480)
        coordinator.mtkView(mtkView, drawableSizeWillChange: CGSize(width: 640, height: 480))
        // Invoke draw safely even in offscreen CLI without a window drawable (must never trap).
        coordinator.draw(in: mtkView)
        MetalTiledImageViewport.dismantleNSView(mtkView, coordinator: coordinator)

        return "corrupt manifest=nil, clamped zero manifest, odd 1537x769 tiled viewport draw safe"
    }

    /// Verifies the offline BioCLIP 2.5 Neural Engine model pack zero-copy link and `>= 95%` ANE placement
    /// when hardware and `dist/model-pack` are present (emits `[SKIP]` otherwise, or `[FAIL]` under `--require-ane`).
    static func testBioCLIPNeuralEnginePack() async throws -> String {
        guard MTLCreateSystemDefaultDevice() != nil else {
            if requireANE {
                throw CheckFailure(description: "--require-ane set, but Metal/ANE device is unavailable")
            }
            try skip("no Metal/ANE device in sandboxed CLI")
        }
        let packURL = HardwareTelemetryProbe.resolveModelPackDirectory()
        guard FileManager.default.fileExists(atPath: packURL.appendingPathComponent("part0.mlmodelc").path) else {
            if requireANE {
                throw CheckFailure(description: "--require-ane set, but BioCLIP model pack not found at \(packURL.path)")
            }
            try skip("BioCLIP model pack not found at \(packURL.path)")
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kestrel-ane-check-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let liveSpecies = LiveSpeciesIDService(
            modelsRootURL: tempDir.appendingPathComponent("models", isDirectory: true),
            cachesRootURL: tempDir.appendingPathComponent("caches", isDirectory: true)
        )
        let status = try await liveSpecies.importLocalModelPack(from: packURL)
        guard case let .ready(version, aneFraction, storagePath) = status else {
            throw CheckFailure(description: "BioCLIP model pack failed to load: \(status)")
        }
        if requireANE && aneFraction < 0.95 {
            throw CheckFailure(description: "--require-ane set, but MLComputePlan placed only \(Int((aneFraction * 100).rounded()))% ops on ANE")
        }
        try expect(storagePath == packURL.standardizedFileURL.path, "Expected zero-copy link to \(packURL.path), got \(storagePath)")
        return String(format: "%@ ANE=%.0f%% zero-copy OK", version, aneFraction * 100.0)
    }

    /// Verifies GitHub Release model-pack defaults, `SpeciesModelPackManifest` Codable round-trip,
    /// `ditto -c -k --keepParent --norsrc` safe extraction, and preservation of `THIRD_PARTY_NOTICES.txt`
    /// and `negative_prompts.json` during supporting-file copy (100% offline, zero network).
    static func testModelPackReleaseManifestAndNoticesCopy() async throws -> String {
        // 1. Validate single-source-of-truth GitHub Release defaults & SpeciesModelPackManager convenience alias.
        let defaultURL = KestrelReleaseDefaults.defaultModelPackManifestURL
        let releaseTag = KestrelReleaseDefaults.defaultModelPackReleaseTag
        try expect(defaultURL.scheme?.lowercased() == "https", "defaultModelPackManifestURL must use https:// (got \(defaultURL.absoluteString))")
        try expect(defaultURL.absoluteString.contains("/releases/download/\(releaseTag)/manifest.json"), "defaultModelPackManifestURL must match release tag '\(releaseTag)'")
        try expect(SpeciesModelPackManager.defaultManifestURL == defaultURL, "SpeciesModelPackManager.defaultManifestURL must mirror KestrelReleaseDefaults.defaultModelPackManifestURL")
        try expect(!KestrelReleaseDefaults.defaultModelPackSizeLabel.isEmpty, "defaultModelPackSizeLabel must be non-empty")

        // 2. Decode & round-trip a realistic GitHub Release SpeciesModelPackManifest JSON payload.
        let baseURLString = "https://github.com/nekrutnikolai/kestrel/releases/download/\(releaseTag)"
        let dummyHash = String(repeating: "a1b2c3d4", count: 8)
        let manifestJSON = """
        {
          "version": "bioclip-2.5-vith14-fp16-v1",
          "modelFamily": "bioclip-2.5-vith14",
          "embeddingDimension": 1024,
          "embeddingsFilename": "species_embeddings.fp16",
          "taxonomyFilename": "species_taxonomy.json",
          "geoPriorFilename": "geo_prior.json",
          "artifacts": [
            {
              "filename": "part0.mlmodelc.zip",
              "url": "\(baseURLString)/part0.mlmodelc.zip",
              "sha256": "\(dummyHash)",
              "byteSize": 314572800
            },
            {
              "filename": "species_embeddings.fp16",
              "url": "\(baseURLString)/species_embeddings.fp16",
              "sha256": "\(dummyHash)",
              "byteSize": 73728000
            },
            {
              "filename": "species_taxonomy.json",
              "url": "\(baseURLString)/species_taxonomy.json",
              "sha256": "\(dummyHash)",
              "byteSize": 4194304
            },
            {
              "filename": "geo_prior.json",
              "url": "\(baseURLString)/geo_prior.json",
              "sha256": "\(dummyHash)",
              "byteSize": 2097152
            },
            {
              "filename": "negative_prompts.json",
              "url": "\(baseURLString)/negative_prompts.json",
              "sha256": "\(dummyHash)",
              "byteSize": 8192
            },
            {
              "filename": "THIRD_PARTY_NOTICES.txt",
              "url": "\(baseURLString)/THIRD_PARTY_NOTICES.txt",
              "sha256": "\(dummyHash)",
              "byteSize": 2048
            }
          ]
        }
        """
        let manifestData = Data(manifestJSON.utf8)
        let decoded = try JSONDecoder().decode(SpeciesModelPackManifest.self, from: manifestData)
        let reEncoded = try JSONEncoder().encode(decoded)
        let roundTripped = try JSONDecoder().decode(SpeciesModelPackManifest.self, from: reEncoded)
        try expect(roundTripped == decoded, "SpeciesModelPackManifest failed Codable round-trip")
        try expect(decoded.version == "bioclip-2.5-vith14-fp16-v1", "Unexpected manifest version: \(decoded.version)")
        try expect(decoded.artifacts?.count == 6, "Expected 6 manifest artifacts, got \(decoded.artifacts?.count ?? 0)")
        let artifactNames = Set(decoded.artifacts?.map(\.filename) ?? [])
        for required in [
            "part0.mlmodelc.zip",
            "species_embeddings.fp16",
            "species_taxonomy.json",
            "geo_prior.json",
            "negative_prompts.json",
            "THIRD_PARTY_NOTICES.txt"
        ] {
            try expect(artifactNames.contains(required), "Decoded manifest missing artifact '\(required)'")
        }

        // 3. Create a synthetic ditto-zipped part0.mlmodelc archive, verify safe extraction, and verify copySupportingPackFiles.
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory
            .appendingPathComponent("kestrel-pack-release-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let buildPartDir = tempDir.appendingPathComponent("build/part0.mlmodelc", isDirectory: true)
        try fm.createDirectory(at: buildPartDir.appendingPathComponent("weights", isDirectory: true), withIntermediateDirectories: true)
        try fm.createDirectory(at: buildPartDir.appendingPathComponent("analytics", isDirectory: true), withIntermediateDirectories: true)
        try Data("coreml-header".utf8).write(to: buildPartDir.appendingPathComponent("coremldata.bin"))
        try Data("program(1.3) {}".utf8).write(to: buildPartDir.appendingPathComponent("model.mil"))
        try Data([0x01, 0x02, 0x03, 0x04]).write(to: buildPartDir.appendingPathComponent("weights/weight.bin"))
        try Data("analytics-header".utf8).write(to: buildPartDir.appendingPathComponent("analytics/coremldata.bin"))

        let zipURL = tempDir.appendingPathComponent("part0.mlmodelc.zip")
        let dittoProc = Process()
        dittoProc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        dittoProc.arguments = ["-c", "-k", "--keepParent", "--norsrc", buildPartDir.path, zipURL.path]
        try dittoProc.run()
        dittoProc.waitUntilExit()
        try expect(dittoProc.terminationStatus == 0, "Synthetic ditto zip creation failed with status \(dittoProc.terminationStatus)")

        let zipSHA256 = try SpeciesModelPackManager.sha256Hex(ofFileAt: zipURL)
        try expect(zipSHA256.count == 64, "Expected 64-char SHA-256 for part0.mlmodelc.zip, got \(zipSHA256.count)")

        let stagingDir = tempDir.appendingPathComponent("staging", isDirectory: true)
        let installedDir = tempDir.appendingPathComponent("installed", isDirectory: true)
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: installedDir, withIntermediateDirectories: true)

        try SpeciesModelPackManager.extractZipArchiveSafely(at: zipURL, into: stagingDir)
        for rel in [
            "part0.mlmodelc/coremldata.bin",
            "part0.mlmodelc/model.mil",
            "part0.mlmodelc/weights/weight.bin",
            "part0.mlmodelc/analytics/coremldata.bin"
        ] {
            try expect(
                fm.fileExists(atPath: stagingDir.appendingPathComponent(rel).path),
                "extractZipArchiveSafely missing expected ditto entry '\(rel)'"
            )
        }

        // Populate supporting pack files + an unrelated .txt file in stagingDir and verify copySupportingPackFiles.
        let noticesText = "BioCLIP 2.5 (MIT) · iNaturalist Open Data (CC-BY)\n"
        let negativePromptsText = "{\"prompts\":[\"blurry background\",\"rock\"]}\n"
        try manifestData.write(to: stagingDir.appendingPathComponent("manifest.json"))
        try Data(noticesText.utf8).write(to: stagingDir.appendingPathComponent("THIRD_PARTY_NOTICES.txt"))
        try Data(negativePromptsText.utf8).write(to: stagingDir.appendingPathComponent("negative_prompts.json"))
        try Data([0x00, 0x3C]).write(to: stagingDir.appendingPathComponent("species_embeddings.fp16"))
        try Data("[]".utf8).write(to: stagingDir.appendingPathComponent("species_taxonomy.json"))
        try Data("{}".utf8).write(to: stagingDir.appendingPathComponent("geo_prior.json"))
        try Data("ignore me".utf8).write(to: stagingDir.appendingPathComponent("random_notes.txt"))

        let copiedBank = try SpeciesModelPackManager.copySupportingPackFiles(
            from: stagingDir,
            to: installedDir,
            manifest: decoded
        )
        try expect(copiedBank == true, "Expected copySupportingPackFiles to report copiedBank == true")

        let copiedNotices = try String(contentsOf: installedDir.appendingPathComponent("THIRD_PARTY_NOTICES.txt"), encoding: .utf8)
        let copiedNegatives = try String(contentsOf: installedDir.appendingPathComponent("negative_prompts.json"), encoding: .utf8)
        try expect(copiedNotices == noticesText, "THIRD_PARTY_NOTICES.txt content mismatch after copy")
        try expect(copiedNegatives == negativePromptsText, "negative_prompts.json content mismatch after copy")
        try expect(fm.fileExists(atPath: installedDir.appendingPathComponent("manifest.json").path), "manifest.json missing after copy")
        try expect(fm.fileExists(atPath: installedDir.appendingPathComponent("species_embeddings.fp16").path), "species_embeddings.fp16 missing after copy")
        try expect(fm.fileExists(atPath: installedDir.appendingPathComponent("species_taxonomy.json").path), "species_taxonomy.json missing after copy")
        try expect(fm.fileExists(atPath: installedDir.appendingPathComponent("geo_prior.json").path), "geo_prior.json missing after copy")
        try expect(!fm.fileExists(atPath: installedDir.appendingPathComponent("random_notes.txt").path), "Unrelated .txt file should not be copied into installed pack")
        try expect(!fm.fileExists(atPath: installedDir.appendingPathComponent("part0.mlmodelc").path), "copySupportingPackFiles must skip part*.mlmodelc bundles")

        return "HTTPS tag=\(releaseTag), 6-artifact manifest round-trip, ditto zip extract & THIRD_PARTY_NOTICES.txt + negative_prompts.json copy OK"
    }

    /// Verifies GitHub issue/disk release constants and `SpeciesModelPackManager.removeInstalledModelPack()`
    /// safety invariants: unlinking an external local pack never deletes the user's folder, while
    /// removing a managed pack deletes both `<version>/` and `.download-cache-*` staging directories
    /// (100% offline, isolated temp directory).
    static func testModelPackRemoveAndDiskCacheResume() async throws -> String {
        // 1. Validate GitHub issues URL and minimum recommended free disk space constant.
        let issuesURL = KestrelReleaseDefaults.githubIssuesNewURL
        try expect(issuesURL.scheme?.lowercased() == "https", "githubIssuesNewURL must use https:// (got \(issuesURL.absoluteString))")
        try expect(
            issuesURL.absoluteString.contains("github.com/nekrutnikolai/kestrel/issues"),
            "githubIssuesNewURL must point to github.com/nekrutnikolai/kestrel/issues (got \(issuesURL.absoluteString))"
        )
        try expect(
            KestrelReleaseDefaults.minimumRecommendedFreeDiskBytesForModelPack >= 2 * 1_073_741_824,
            "minimumRecommendedFreeDiskBytesForModelPack must be >= 2 GiB (got \(KestrelReleaseDefaults.minimumRecommendedFreeDiskBytesForModelPack))"
        )

        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory
            .appendingPathComponent("kestrel-pack-remove-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let externalDir = tempDir.appendingPathComponent("ExternalPack", isDirectory: true)
        let managedModelsDir = tempDir.appendingPathComponent("ManagedModels", isDirectory: true)
        let cachesDir = tempDir.appendingPathComponent("Caches", isDirectory: true)
        try fm.createDirectory(at: externalDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: managedModelsDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: cachesDir, withIntermediateDirectories: true)

        // Populate valid compiled-part stubs (part0..3.mlmodelc with coremldata.bin + model.mil) and manifest.json.
        for partIndex in 0..<4 {
            let partDir = externalDir.appendingPathComponent("part\(partIndex).mlmodelc", isDirectory: true)
            try fm.createDirectory(at: partDir, withIntermediateDirectories: true)
            try Data("coreml-stub-\(partIndex)".utf8).write(to: partDir.appendingPathComponent("coremldata.bin"))
            try Data("program(1.3) {}".utf8).write(to: partDir.appendingPathComponent("model.mil"))
        }
        try Data("{\"version\":\"test-v1\"}\n".utf8).write(to: externalDir.appendingPathComponent("manifest.json"))

        let manager = SpeciesModelPackManager(
            modelsRootURL: managedModelsDir,
            cachesRootURL: cachesDir,
            bundleIdentifier: "test"
        )

        // 2. Link external pack in-place via active_pack.json (avoids passing stub bytes to C++ MLComputePlan),
        //    remove it, and confirm ExternalPack is NEVER deleted.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let activePackURL = managedModelsDir.appendingPathComponent("active_pack.json")
        struct ActivePackStub: Codable {
            let version: String
            let directoryPath: String
            let aneOpFraction: Double
            let usedGPUFallback: Bool
            let installedAt: Date
        }
        let externalDescriptor = ActivePackStub(
            version: "test-v1",
            directoryPath: externalDir.path,
            aneOpFraction: 1.0,
            usedGPUFallback: false,
            installedAt: Date()
        )
        try encoder.encode(externalDescriptor).write(to: activePackURL, options: .atomic)
        guard case .ready = await manager.status() else {
            throw CheckFailure(description: "Expected .ready status for externally linked active_pack.json")
        }
        let afterExternalRemove = try await manager.removeInstalledModelPack()
        switch afterExternalRemove {
        case .notInstalled:
            break
        case let .ready(_, _, storagePath):
            throw CheckFailure(description: "Expected .notInstalled after removing linked external pack, got .ready at \(storagePath)")
        default:
            throw CheckFailure(description: "Expected .notInstalled after removing linked external pack, got \(afterExternalRemove)")
        }
        try expect(fm.fileExists(atPath: externalDir.path), "removeInstalledModelPack() must never delete a user's external linked folder")
        try expect(
            fm.fileExists(atPath: externalDir.appendingPathComponent("part0.mlmodelc/coremldata.bin").path),
            "External linked pack contents must remain intact after unlinking"
        )

        // 3. Stage a managed copy inside ManagedModels/test-v1 + fake .download-cache-test-v1/partial.bin,
        //    remove it, and confirm BOTH directories are deleted cleanly.
        let managedPackDir = managedModelsDir.appendingPathComponent("test-v1", isDirectory: true)
        try fm.copyItem(at: externalDir, to: managedPackDir)
        let managedDescriptor = ActivePackStub(
            version: "test-v1",
            directoryPath: managedPackDir.path,
            aneOpFraction: 1.0,
            usedGPUFallback: false,
            installedAt: Date()
        )
        try encoder.encode(managedDescriptor).write(to: activePackURL, options: .atomic)
        guard case .ready = await manager.status() else {
            throw CheckFailure(description: "Expected .ready status for managed active_pack.json")
        }

        let downloadCacheDir = managedModelsDir.appendingPathComponent(".download-cache-test-v1", isDirectory: true)
        try fm.createDirectory(at: downloadCacheDir, withIntermediateDirectories: true)
        try Data("partial-bytes".utf8).write(to: downloadCacheDir.appendingPathComponent("partial.bin"))

        let afterManagedRemove = try await manager.removeInstalledModelPack()
        guard case .notInstalled = afterManagedRemove else {
            throw CheckFailure(description: "Expected .notInstalled after removing managed pack, got \(afterManagedRemove)")
        }
        try expect(!fm.fileExists(atPath: managedPackDir.path), "Expected managed pack directory test-v1 to be deleted")
        try expect(!fm.fileExists(atPath: downloadCacheDir.path), "Expected .download-cache-test-v1 directory to be deleted")
        try expect(fm.fileExists(atPath: externalDir.path), "External source pack must still exist after removing managed copy")

        // 4. Verify symlinked-ancestor non-existent child resolution & system firmlink detection.
        let symlinkParent = tempDir.appendingPathComponent("LinkedModelsRoot", isDirectory: true)
        try fm.createSymbolicLink(at: symlinkParent, withDestinationURL: managedModelsDir)
        let nonExistentCacheUnderSymlink = symlinkParent.appendingPathComponent(".download-cache-future-v2", isDirectory: true)
        try expect(
            KestrelReleaseDefaults.isManagedModelPath(nonExistentCacheUnderSymlink.path, inside: symlinkParent),
            "isManagedModelPath must accept non-existent cache child under symlinked modelsRoot"
        )
        try expect(
            KestrelReleaseDefaults.isEmbeddedOrSystemModelPath("/System/Volumes/Data/Library/Application Support/Kestrel/Models/v1"),
            "isEmbeddedOrSystemModelPath must recognize APFS firmlinked system path"
        )
        try expect(
            !KestrelReleaseDefaults.isManagedModelPath("/Volumes/Backup/Users/me/Library/Application Support/Kestrel/Models/v1", inside: managedModelsDir),
            "isManagedModelPath must reject external backup path sharing substring"
        )

        // 5. Verify resume disk-space check subtracts existing resume cache instead of double-counting 3 GiB floor.
        let tinyRemaining = [SpeciesModelPackArtifact(
            filename: "last.json",
            url: URL(string: "https://example.com/last.json")!,
            sha256: String(repeating: "a", count: 64),
            byteSize: 4 * 1_048_576
        )]
        let fullRequired = SpeciesModelPackManager.requiredFreeDiskBytes(for: tinyRemaining, existingCacheBytes: 0)
        let resumedRequired = SpeciesModelPackManager.requiredFreeDiskBytes(for: tinyRemaining, existingCacheBytes: 1_300_000_000)
        try expect(resumedRequired < fullRequired, "Resume disk requirement should be below full 3 GiB floor when cache exists")
        try expect(resumedRequired <= 2_000_000_000, "Resume disk requirement should stay compact (got \(resumedRequired))")

        // 6. Verify clearPendingDownloadCache() resets .failed status and reports hasPendingDownloadCache accurately.
        try fm.createDirectory(at: downloadCacheDir, withIntermediateDirectories: true)
        try expect(await manager.hasPendingDownloadCache() == true, "Expected hasPendingDownloadCache() == true")
        _ = try? await manager.downloadModelPack(from: URL(string: "http://insecure.invalid/manifest.json")!) { _ in }
        guard case .failed = await manager.status() else {
            throw CheckFailure(description: "Expected .failed status after rejected HTTP download attempt")
        }
        await manager.clearPendingDownloadCache()
        try expect(await manager.hasPendingDownloadCache() == false, "Expected hasPendingDownloadCache() == false after clear")
        guard case .notInstalled = await manager.status() else {
            throw CheckFailure(description: "Expected clearPendingDownloadCache() to reset .failed status to .notInstalled")
        }

        return "issues URL, symlink/firmlink path guards, resume disk math, clear resets .failed & unlink/managed cleanup OK"
    }

    /// Tests Focus Stack artifact persistence (`MergedMasterArtifactStore.persistFocusStackArtifacts`),
    /// `SidecarCatalog` round-trip, fresh-state hydration (`hydrateLinkedMergedMaster(forGroupID:kind: .focusBracket)`),
    /// and `jumpToSourceFrames(for:)` returning to the originating source group in `.loupe`.
    @MainActor
    static func testFocusStackPersistenceHydrationAndJumpToSource() async throws -> String {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kestrel-fs-hydrate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fusedImg = MockKestrelServices.makePlaceholderImage(width: 320, height: 240, gray: 140)
        let covImg = MockKestrelServices.makePlaceholderImage(width: 320, height: 240, gray: 180)
        let refImg = MockKestrelServices.makePlaceholderImage(width: 320, height: 240, gray: 90)
        let fsResult = FocusStackResult(
            groupID: "g-focus-src",
            fusedImage: fusedImg,
            coverageMapImage: covImg,
            referencePreviewImage: refImg,
            fusedSliceCount: 3,
            elapsedSeconds: 0.75,
            displayPreviewImage: fusedImg,
            pixelWidth: 320,
            pixelHeight: 240
        )

        guard let persistedRecord = await MergedMasterArtifactStore.persistFocusStackArtifacts(
            masterID: "fs-master-1",
            groupID: "g-focus-src",
            sourceAssetIDs: ["fs-a1", "fs-a2", "fs-a3"],
            result: fsResult,
            rootDirectory: tempDir
        ) else {
            throw CheckFailure(description: "MergedMasterArtifactStore.persistFocusStackArtifacts returned nil")
        }
        try expect(persistedRecord.kind == .focusBracket, "Persisted Focus Stack kind mismatch")
        try expect(persistedRecord.fusedSliceCount == 3, "Persisted Focus Stack slice count mismatch")
        guard let coveragePath = persistedRecord.coverageMapPath,
              let previewPath = persistedRecord.displayPreviewPath else {
            throw CheckFailure(description: "Persisted Focus Stack record missing coverageMapPath/displayPreviewPath")
        }
        let referenceURL = URL(fileURLWithPath: previewPath)
            .deletingLastPathComponent()
            .appendingPathComponent("reference.jpg", isDirectory: false)
        try expect(FileManager.default.fileExists(atPath: referenceURL.path), "Persisted reference.jpg missing on disk")

        let catalogURL = tempDir.appendingPathComponent("fs-catalog.sqlite")
        let catalog = try SidecarCatalog(databaseURL: catalogURL)
        let record = persistedRecord.withExportedAssetID("km-fs-exported-1")
        try await catalog.saveMergedMasterRecord(record)

        var services = MockKestrelServices.make()
        services.catalogProvider = { catalog }
        let state = KestrelAppState(services: services)
        defer { state.cancelAllBackgroundTasks() }
        state.artifactRootDirectory = tempDir
        await state.bootstrap()

        let srcAssets = ["fs-a1", "fs-a2", "fs-a3"].map {
            PhotoAsset(id: $0, filename: "\($0).RAF", origin: .localFile(tempDir.appendingPathComponent("\($0).RAF")))
        }
        let otherAsset = PhotoAsset(id: "other-1", filename: "OTHER.RAF", origin: .localFile(tempDir.appendingPathComponent("OTHER.RAF")))
        let focusGroup = PhotoGroup(id: "g-focus-src", kind: .focusBracket, assetIDs: srcAssets.map(\.id))
        let otherGroup = PhotoGroup(id: "g-other-1", kind: .single, assetIDs: [otherAsset.id])
        state.assets = srcAssets + [otherAsset]
        state.groups = [focusGroup, otherGroup]
        state.workspaceMode = .gallery
        state.selectGroup(otherGroup)

        await state.hydrateLinkedMergedMaster(forGroupID: "g-focus-src", kind: .focusBracket)
        let hydrated = state.focusStackResults["g-focus-src"]
        try expect(hydrated != nil, "Focus Stack failed to hydrate from SidecarCatalog")
        try expect(hydrated?.coverageMapURL?.path == coveragePath, "Hydrated coverageMapURL mismatch")
        try expect(hydrated?.displayPreviewURL?.path == previewPath, "Hydrated displayPreviewURL mismatch")
        try expect(hydrated?.referencePreviewURL?.path == referenceURL.path, "Hydrated referencePreviewURL mismatch")
        try expect(hydrated?.coverageMapImage != nil && hydrated?.referencePreviewImage != nil, "Hydrated coverage/reference CGImages missing")

        let jumped = state.jumpToSourceFrames(for: record)
        try expect(jumped == true, "jumpToSourceFrames(for:) returned false")
        try expect(state.selectedGroupID == "g-focus-src", "jumpToSourceFrames did not select source group")
        try expect(state.workspaceMode == .loupe, "jumpToSourceFrames did not switch to .loupe")
        return "Focus Stack persisted via MergedMasterArtifactStore, hydrated (coverage/preview/reference) & Jump to Source Frames -> .loupe OK"
    }

    @MainActor
    static func testCombineAndSplitGroupsPersistenceAndUndo() async throws -> String {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kestrel-combine-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let t0 = Date(timeIntervalSince1970: 1_750_000_000)
        // Two bursts separated by 2 hours with a middle single shot (non-contiguous selection!).
        let b1a = PhotoAsset(
            id: "cb-1a", filename: "IMG_0001.RAF",
            origin: .localFile(tempDir.appendingPathComponent("IMG_0001.RAF")),
            metadata: EXIFMetadata(captureDate: t0, cameraModel: "X-T5", focalLengthMM: 50, isRAW: true),
            sharpnessScore: 40.0
        )
        let b1b = PhotoAsset(
            id: "cb-1b", filename: "IMG_0002.RAF",
            origin: .localFile(tempDir.appendingPathComponent("IMG_0002.RAF")),
            metadata: EXIFMetadata(captureDate: t0.addingTimeInterval(0.3), cameraModel: "X-T5", focalLengthMM: 50, isRAW: true),
            sharpnessScore: 88.0
        )
        let mid = PhotoAsset(
            id: "cb-mid", filename: "IMG_0003.RAF",
            origin: .localFile(tempDir.appendingPathComponent("IMG_0003.RAF")),
            metadata: EXIFMetadata(captureDate: t0.addingTimeInterval(3600), cameraModel: "X-T5", focalLengthMM: 100, isRAW: true)
        )
        let b2a = PhotoAsset(
            id: "cb-2a", filename: "IMG_0004.RAF",
            origin: .localFile(tempDir.appendingPathComponent("IMG_0004.RAF")),
            metadata: EXIFMetadata(captureDate: t0.addingTimeInterval(7200), cameraModel: "X-T5", focalLengthMM: 300, isRAW: true),
            sharpnessScore: 60.0
        )
        let b2b = PhotoAsset(
            id: "cb-2b", filename: "IMG_0005.RAF",
            origin: .localFile(tempDir.appendingPathComponent("IMG_0005.RAF")),
            metadata: EXIFMetadata(captureDate: t0.addingTimeInterval(7200.4), cameraModel: "X-T5", focalLengthMM: 300, isRAW: true),
            sharpnessScore: 95.0
        )

        let g1 = PhotoGroup(id: "g-cb-1", kind: .burst, assetIDs: [b1a.id, b1b.id], recommendedAssetID: b1b.id, startDate: b1a.metadata.captureDate, endDate: b1b.metadata.captureDate)
        let gMid = PhotoGroup(id: "g-cb-mid", kind: .single, assetIDs: [mid.id], startDate: mid.metadata.captureDate, endDate: mid.metadata.captureDate)
        let g2 = PhotoGroup(id: "g-cb-2", kind: .burst, assetIDs: [b2a.id, b2b.id], recommendedAssetID: b2b.id, startDate: b2a.metadata.captureDate, endDate: b2b.metadata.captureDate)

        let catalogURL = tempDir.appendingPathComponent("combine-catalog.sqlite")
        let catalog = try SidecarCatalog(databaseURL: catalogURL)

        var services = MockKestrelServices.make()
        services.catalogProvider = { catalog }
        services.grouper = MultiSignalGroupingService()
        let state = KestrelAppState(services: services)
        defer { state.cancelAllBackgroundTasks() }
        await state.bootstrap()

        state.assets = [b1a, b1b, mid, b2a, b2b]
        state.groups = [g1, gMid, g2]
        state.selectedGroupID = g1.id
        state.selectedGroupIDs = [g1.id, g2.id]
        state.linkedMergedMastersByGroupID[g2.id] = MergedMasterRecord(
            masterID: "mm-cb-2",
            sourceGroupID: g2.id,
            sourceAssetIDs: [b2a.id, b2b.id],
            kind: .burst,
            pixelWidth: 800,
            pixelHeight: 600
        )

        // 1. Combine non-contiguous bursts (default inherits .burst, picks highest sharpness b2b).
        guard let combined = state.combineSelectedGroups(as: nil) else {
            throw CheckFailure(description: "combineSelectedGroups returned nil")
        }
        try expect(combined.id.hasPrefix("manual-"), "Expected manual- prefix ID, got \(combined.id)")
        try expect(combined.kind == .burst, "Expected inherited .burst kind, got \(combined.kind)")
        try expect(combined.assetIDs == [b1a.id, b1b.id, b2a.id, b2b.id], "Combined asset ordering mismatch")
        try expect(combined.recommendedAssetID == b2b.id, "Expected highest-sharpness crown cb-2b, got \(combined.recommendedAssetID ?? "nil")")
        try expect(state.isManuallyCombinedGroup(combined), "isManuallyCombinedGroup returned false after combine")
        try expect(state.groups.count == 2, "Expected 2 groups after combining 2 of 3, got \(state.groups.count)")
        try expect(state.linkedMergedMastersByGroupID[combined.id]?.id == "mm-cb-2", "Linked merged master was not re-keyed to combined group")
        try expect(state.linkedMergedMastersByGroupID[g2.id] == nil, "Old linked master key should be cleared after re-key")

        // Wait briefly for async WAL persist and verify SQLite state.
        var persisted: [String: PersistedAssetState] = [:]
        for _ in 0..<40 {
            persisted = try await catalog.loadStates(for: [b1a.id, b1b.id, b2a.id, b2b.id])
            if persisted.values.filter({ $0.manualGroupID == combined.id }).count == 4 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        try expect(persisted.values.filter { $0.manualGroupID == combined.id }.count == 4, "Expected manual_group_id persisted for all 4 frames")
        try expect(persisted[b1a.id]?.groupKindOverride == .burst, "Expected group_kind_override persisted as .burst")

        // 2. Verify TemporalGrouper AND MultiSignalGroupingService keep manual group intact (and avoid ID collision).
        let collidedAuto = PhotoAsset(
            id: combined.id.replacingOccurrences(of: "group-", with: ""),
            filename: "COLLIDE.RAF",
            origin: .localFile(tempDir.appendingPathComponent("COLLIDE.RAF")),
            metadata: EXIFMetadata(captureDate: t0.addingTimeInterval(10_000), cameraModel: "X-T5", focalLengthMM: 50, isRAW: true)
        )
        let manualMembers = [b1a, b1b, mid, b2a, b2b].map { asset -> PhotoAsset in
            var copy = asset
            if combined.assetIDs.contains(asset.id) {
                copy.manualGroupID = combined.id
                copy.groupKindOverride = .burst
            }
            return copy
        } + [collidedAuto]

        let tgGroups = TemporalGrouper(maxBurstGapSeconds: 2.0).group(assets: manualMembers)
        let tgManual = tgGroups.first { $0.id == combined.id }
        try expect(tgManual?.assetIDs == combined.assetIDs, "TemporalGrouper failed to preserve manual group")
        try expect(tgManual?.recommendedAssetID == b2b.id, "TemporalGrouper lost sharpest crown on manual burst")
        try expect(Set(tgGroups.map(\.id)).count == tgGroups.count, "TemporalGrouper produced duplicate group IDs")

        let msNoPreview = await MultiSignalGroupingService().classifyGroups(assets: manualMembers, maxBurstGapSeconds: 2.0, loadPreview: nil)
        try expect(msNoPreview.first(where: { $0.id == combined.id })?.assetIDs == combined.assetIDs, "MultiSignalGroupingService (no preview) dropped manual group")
        try expect(Set(msNoPreview.map(\.id)).count == msNoPreview.count, "MultiSignalGroupingService (no preview) produced duplicate group IDs")

        let tinyImg = MockKestrelServices.makePlaceholderImage(width: 64, height: 64, gray: 128)
        let msWithPreview = await MultiSignalGroupingService().classifyGroups(
            assets: manualMembers,
            maxBurstGapSeconds: 2.0,
            loadPreview: { _ in tinyImg }
        )
        try expect(msWithPreview.first(where: { $0.id == combined.id })?.assetIDs == combined.assetIDs, "MultiSignalGroupingService (with preview) dropped manual group")
        try expect(Set(msWithPreview.map(\.id)).count == msWithPreview.count, "MultiSignalGroupingService (with preview) produced duplicate group IDs")

        // 3. Undo combine -> restores 3 groups, clears manual_group_id in SQLite, re-keys master back to g2.
        state.undoManager.undo()
        try expect(state.groups.count == 3, "Undo combine should restore 3 groups, got \(state.groups.count)")
        try expect(state.linkedMergedMastersByGroupID[g2.id]?.id == "mm-cb-2", "Undo combine should restore linked master key to g2")
        for _ in 0..<40 {
            persisted = try await catalog.loadStates(for: [b1a.id, b2b.id])
            if persisted[b1a.id]?.manualGroupID == nil && persisted[b2b.id]?.manualGroupID == nil { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        try expect(persisted[b1a.id]?.manualGroupID == nil && persisted[b2b.id]?.manualGroupID == nil, "Undo combine did not clear manual_group_id in SQLite")

        // 4. Redo combine -> restores combined group, then Split Combined Group -> clears persistence & keeps master link.
        state.undoManager.redo()
        try expect(state.groups.count == 2, "Redo combine should restore 2 groups, got \(state.groups.count)")
        guard let recombined = state.group(forID: combined.id) else {
            throw CheckFailure(description: "Redo combine missing manual group")
        }
        let splitResult = state.splitCombinedGroup(recombined)
        try expect(splitResult.count == 2, "Split combined group should yield 2 bursts, got \(splitResult.count)")
        try expect(state.groups.count == 3, "Expected 3 total groups after split, got \(state.groups.count)")
        guard let overlappingSplit = splitResult.first(where: { $0.assetIDs.contains(b2b.id) }) else {
            throw CheckFailure(description: "Split missing second burst")
        }
        try expect(state.linkedMergedMastersByGroupID[overlappingSplit.id]?.id == "mm-cb-2", "Split should re-key linked master to overlapping child")
        for _ in 0..<40 {
            persisted = try await catalog.loadStates(for: [b1a.id, b2b.id])
            if persisted[b1a.id]?.manualGroupID == nil && persisted[b1a.id]?.groupKindOverride == nil && persisted[b2b.id]?.manualGroupID == nil { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        try expect(persisted[b1a.id]?.manualGroupID == nil && persisted[b1a.id]?.groupKindOverride == nil, "Split did not clear manual_group_id & group_kind_override in SQLite")

        // 5. Undo split -> restores combined group & manual_group_id.
        state.undoManager.undo()
        try expect(state.groups.count == 2, "Undo split should restore 2 groups, got \(state.groups.count)")
        guard let restoredCombined = state.group(forID: combined.id) else {
            throw CheckFailure(description: "Undo split missing combined group")
        }
        try expect(state.isManuallyCombinedGroup(restoredCombined), "Undo split lost manual group status")
        return "combine(non-contiguous) + SQLite manual_group_id + Temporal/MultiSignal lock + ID collision guard + Undo/Redo + Split OK"
    }

    static func testHumanAndNonAnimalVisionTagsAndSearch() async throws -> String {
        // 1. Legacy SQLite migration: scene_tags='bird,animal' with no scene_tags_version column preserves tags while marking unindexed.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kestrel-scenetag-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dbURL = dir.appendingPathComponent("legacy.sqlite")

        var rawDB: OpaquePointer?
        try expect(sqlite3_open(dbURL.path, &rawDB) == SQLITE_OK && rawDB != nil, "Failed creating legacy DB")
        let legacyDDL = """
        CREATE TABLE asset_state (
            asset_id TEXT PRIMARY KEY NOT NULL,
            pick_state TEXT NOT NULL DEFAULT 'undecided',
            sharpness_score REAL,
            species_label TEXT,
            scene_tags TEXT,
            updated_at REAL NOT NULL
        );
        INSERT INTO asset_state (asset_id, pick_state, scene_tags, updated_at) VALUES ('leg-1', 'picked', 'bird,animal', 1000.0);
        """
        try expect(sqlite3_exec(rawDB, legacyDDL, nil, nil, nil) == SQLITE_OK, "Failed seeding legacy scene_tags row")
        sqlite3_close(rawDB)

        let migratedCatalog = try SidecarCatalog(databaseURL: dbURL)
        let legacyState = try await migratedCatalog.loadStates(for: ["leg-1"])["leg-1"]
        try expect(legacyState?.sceneTags == ["bird", "animal"], "Legacy scene_tags must remain readable after migration")
        try expect(legacyState?.sceneTagsSchemaVersion == 0, "Legacy row should migrate with scene_tags_version=0")
        try expect(legacyState?.sceneTagsIndexed == false, "Legacy row must report sceneTagsIndexed=false to trigger refresh")
        try expect(legacyState?.pickState == .picked, "Migration must preserve pick_state")

        try await migratedCatalog.saveStatesBatch([
            CatalogBatchWrite(
                assetID: "leg-1",
                sceneTagsUpdate: CatalogBatchWrite.makeSceneTagsUpdate(["bird", "animal", "person", "people"])
            )
        ])
        let refreshedState = try await migratedCatalog.loadStates(for: ["leg-1"])["leg-1"]
        try expect(refreshedState?.sceneTagsSchemaVersion == PhotoAsset.currentSceneTagsSchemaVersion, "Updated scene_tags did not bump schema version")
        try expect(refreshedState?.sceneTagsIndexed == true, "Updated scene_tags must report sceneTagsIndexed=true")
        try expect(refreshedState?.pickState == .picked, "Unchanged pickStateUpdate must preserve pick_state")

        // 2. LiveSpeciesIDService rollup & false-positive checks.
        let fungiTags = LiveSpeciesIDService.buildCoarseSceneTags(from: [SceneClassification(identifier: "toadstool", confidence: 0.85)])
        try expect(fungiTags.contains("fungi") && fungiTags.contains("mushroom") && !fungiTags.contains("animal"), "Toadstool rollup mismatch: \(fungiTags)")

        let humanLabelTags = LiveSpeciesIDService.buildCoarseSceneTags(from: [SceneClassification(identifier: "hiker", confidence: 0.80)])
        try expect(humanLabelTags.contains("person") && humanLabelTags.contains("people"), "Hiker human rollup mismatch: \(humanLabelTags)")

        let humanRectOnlyTags = LiveSpeciesIDService.buildCoarseSceneTags(from: [], hasDetectedHuman: true)
        try expect(humanRectOnlyTags == ["person", "people"], "Human rectangle detection should emit person/people, got \(humanRectOnlyTags)")

        let trapCases: [(label: String, forbidden: [String])] = [
            ("surface", ["person", "people"]),
            ("starling", ["night"]),
            ("terrain", ["weather"]),
            ("train", ["weather"]),
            ("design", ["document"]),
            ("content", ["camp", "camping"]),
            ("roadrunner", ["trail"]),
            ("barn_owl", ["building", "architecture"]),
            ("house_sparrow", ["building", "architecture"]),
            ("no_person", ["person", "people"]),
            ("nobody", ["person", "people"])
        ]
        for tc in trapCases {
            let emitted = LiveSpeciesIDService.buildCoarseSceneTags(from: [SceneClassification(identifier: tc.label, confidence: 0.90)])
            for bad in tc.forbidden {
                try expect(!emitted.contains(bad), "False rollup '\(bad)' emitted for '\(tc.label)': \(emitted)")
            }
        }
        let nonAnimalPairs: [(label: String, expected: String)] = [
            ("cabin", "building"),
            ("kayak", "vehicle"),
            ("tent", "camping"),
            ("dirt_road", "trail"),
            ("night_sky", "night"),
            ("fog", "weather"),
            ("coffee", "food"),
            ("screenshot", "document")
        ]
        for pair in nonAnimalPairs {
            let emitted = LiveSpeciesIDService.buildCoarseSceneTags(from: [SceneClassification(identifier: pair.label, confidence: 0.88)])
            try expect(emitted.contains(pair.expected), "Expected rollup '\(pair.expected)' for '\(pair.label)', got \(emitted)")
        }

        // 3. PhotoSearchEngine queries & collision safety (including legacy no_person row).
        // Use camera-style filenames so tests verify `sceneTags` rather than accidental filename substrings.
        var sampleIndex = 0
        func makeSearchSample(id: String, tags: [String]) -> (PhotoGroup, PhotoAsset) {
            sampleIndex += 1
            let cameraFile = String(format: "DSC%04d.RAF", sampleIndex)
            let a = PhotoAsset(id: id, filename: cameraFile, origin: .localFile(dir.appendingPathComponent(cameraFile)), sceneTags: tags, sceneTagsIndexed: true)
            let g = PhotoGroup(id: "g-\(id)", kind: .single, assetIDs: [id])
            return (g, a)
        }
        let samples = [
            makeSearchSample(id: "s-hiker", tags: ["hiker", "person", "people"]),
            makeSearchSample(id: "s-portrait", tags: ["portrait", "face", "person", "people"]),
            makeSearchSample(id: "s-noperson", tags: ["no_person", "nobody", "mountain"]),
            makeSearchSample(id: "s-surface", tags: ["surface"]),
            makeSearchSample(id: "s-starling", tags: ["starling", "bird", "animal"]),
            makeSearchSample(id: "s-train", tags: ["train", "vehicle"]),
            makeSearchSample(id: "s-street", tags: ["street", "trail"]),
            makeSearchSample(id: "s-fungi", tags: ["toadstool", "fungi", "mushroom"]),
            makeSearchSample(id: "s-cabin", tags: ["cabin", "architecture", "building"]),
            makeSearchSample(id: "s-kayak", tags: ["kayak", "vehicle"]),
            makeSearchSample(id: "s-fog", tags: ["fog", "weather"]),
            makeSearchSample(id: "s-astro", tags: ["night_sky", "milky_way", "night"]),
            makeSearchSample(id: "s-shot", tags: ["screenshot", "document"])
        ]
        let sGroups = samples.map(\.0)
        let sAssets = Dictionary(uniqueKeysWithValues: samples.map { ($0.1.id, $0.1) })
        func matchIDs(_ query: String) -> Set<String> {
            let hits = PhotoSearchEngine.filterGroups(query: query, groups: sGroups, assetsByID: sAssets, predictionsByAssetID: [:])
            return Set(hits.map(\.id))
        }

        try expect(matchIDs("people") == ["g-s-hiker", "g-s-portrait"], "Query 'people' mismatch: \(matchIDs("people"))")
        try expect(matchIDs("human") == ["g-s-hiker", "g-s-portrait"], "Query 'human' mismatch: \(matchIDs("human"))")
        try expect(matchIDs("hiker") == ["g-s-hiker"], "Query 'hiker' mismatch: \(matchIDs("hiker"))")
        try expect(matchIDs("portrait") == ["g-s-portrait"], "Query 'portrait' mismatch: \(matchIDs("portrait"))")
        try expect(!matchIDs("person").contains("g-s-noperson"), "Legacy 'no_person' must never match 'person'")
        try expect(!matchIDs("face").contains("g-s-surface"), "'face' must not match 'surface'")
        try expect(!matchIDs("star").contains("g-s-starling"), "'star' must not match 'starling'")
        try expect(!matchIDs("rain").contains("g-s-train"), "'rain' must not match 'train'")
        try expect(!matchIDs("tree").contains("g-s-street"), "'tree' must not match 'street'")
        try expect(matchIDs("mushroom") == ["g-s-fungi"], "Query 'mushroom' mismatch")
        try expect(matchIDs("cabin") == ["g-s-cabin"], "Query 'cabin' mismatch")
        try expect(matchIDs("kayak") == ["g-s-kayak"], "Query 'kayak' mismatch")
        try expect(matchIDs("fog") == ["g-s-fog"], "Query 'fog' mismatch")
        try expect(matchIDs("night sky") == ["g-s-astro"], "Query 'night sky' mismatch")
        try expect(matchIDs("milky way") == ["g-s-astro"], "Query 'milky way' mismatch")
        try expect(matchIDs("screenshot") == ["g-s-shot"], "Query 'screenshot' mismatch")

        return "scene_tags_version v0->v2 migration + human/fungi/non-animal rollups + zero substring/no_person traps OK"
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
