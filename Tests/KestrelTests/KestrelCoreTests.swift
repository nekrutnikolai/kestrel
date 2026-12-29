#if canImport(Testing)
import CoreGraphics
import Foundation
import ImageIO
import KestrelCore
import Testing
import UniformTypeIdentifiers

@Suite("KestrelCore Foundation")
struct KestrelCoreTests {
    @Test("TemporalGrouper clusters rapid bursts and splits on time gap or focal change")
    func temporalGrouping() {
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
        #expect(groups.count == 3)
        #expect(groups[0].kind == .burst)
        #expect(groups[0].assetIDs == ["a1", "a2", "a3"])
        #expect(groups[0].recommendedAssetID == "a2")
        #expect(groups[1].kind == .single)
        #expect(groups[1].assetIDs == ["b1"])
        #expect(groups[2].kind == .single)
        #expect(groups[2].assetIDs == ["c1"])
    }

    @Test("SidecarCatalog persists and reloads pick states, sharpness, and species")
    func sidecarCatalogRoundTrip() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kestrel-cat-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("catalog.sqlite")

        let catalog = try SidecarCatalog(databaseURL: dbURL)
        try await catalog.saveState(assetID: "shot-1", pickState: .picked, sharpnessScore: 88.5, speciesLabel: "Falco sparverius")
        try await catalog.saveState(assetID: "shot-2", pickState: .rejected)

        let reopened = try SidecarCatalog(databaseURL: dbURL)
        let loaded = try await reopened.loadAllStates()
        #expect(loaded["shot-1"]?.pickState == .picked)
        #expect(loaded["shot-1"]?.sharpness == 88.5)
        #expect(loaded["shot-1"]?.species == "Falco sparverius")
        #expect(loaded["shot-2"]?.pickState == .rejected)
    }

    @Test("FolderScanner and EXIFExtractor scan synthetic image files")
    func folderScannerAndEXIF() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kestrel-scan-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let imgURL = dir.appendingPathComponent("bird_01.jpg")
        try writeSyntheticJPEG(to: imgURL, width: 256, height: 192, sharpPattern: true)

        let scanned = try await FolderScanner().scan(folderURL: dir)
        #expect(scanned.count == 1)
        #expect(scanned[0].filename == "bird_01.jpg")
        #expect(scanned[0].metadata.pixelWidth == 256)
        #expect(scanned[0].metadata.pixelHeight == 192)
        #expect(scanned[0].metadata.isRAW == false)
    }
}

func writeSyntheticJPEG(to url: URL, width: Int, height: Int, sharpPattern: Bool) throws {
    let cs = CGColorSpaceCreateDeviceRGB()
    var pixels = [UInt8](repeating: 0, count: width * height * 4)
    for y in 0..<height {
        for x in 0..<width {
            let idx = (y * width + x) * 4
            let val: UInt8
            if sharpPattern {
                val = ((x / 4 + y / 4) % 2 == 0) ? 240 : 15
            } else {
                val = UInt8(120 + (x * 16 / max(1, width)))
            }
            pixels[idx] = val
            pixels[idx + 1] = val
            pixels[idx + 2] = val
            pixels[idx + 3] = 255
        }
    }
    let ctx = CGContext(
        data: &pixels,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    let cgImage = ctx.makeImage()!
    let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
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
    CGImageDestinationFinalize(dest)
}
#endif
