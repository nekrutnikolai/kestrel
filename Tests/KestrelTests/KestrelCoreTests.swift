#if canImport(Testing)
import CoreGraphics
import Foundation
import ImageIO
import KestrelCore
import Testing
import UniformTypeIdentifiers

enum SyntheticImageTestError: Error {
    case creationFailed
}

@Suite("KestrelCore Foundation")
struct KestrelCoreTests {
    @Test("TemporalGrouper withholds crown until ranked and clusters bursts cleanly")
    func temporalGrouping() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let unranked = [
            PhotoAsset(
                id: "u1", filename: "IMG_0001.ARW", origin: .localFile(URL(fileURLWithPath: "/tmp/u1.ARW")),
                metadata: EXIFMetadata(captureDate: t0, cameraModel: "ILCE-7M4", focalLengthMM: 600, isRAW: true)
            ),
            PhotoAsset(
                id: "u2", filename: "IMG_0002.ARW", origin: .localFile(URL(fileURLWithPath: "/tmp/u2.ARW")),
                metadata: EXIFMetadata(captureDate: t0.addingTimeInterval(0.2), cameraModel: "ILCE-7M4", focalLengthMM: 600, isRAW: true)
            )
        ]
        let unrankedGroups = TemporalGrouper().group(assets: unranked)
        #expect(unrankedGroups[0].recommendedAssetID == nil)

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
                id: "b1", filename: "IMG_0004.ARW", origin: .localFile(URL(fileURLWithPath: "/tmp/4.ARW")),
                metadata: EXIFMetadata(captureDate: t0.addingTimeInterval(15.0), cameraModel: "ILCE-7M4", focalLengthMM: 600, isRAW: true)
            )
        ]
        let groups = TemporalGrouper().group(assets: ranked)
        #expect(groups.count == 2)
        #expect(groups[0].recommendedAssetID == "a2")
    }

    @Test("SidecarCatalog supports batch IN queries and explicit nullable field clearing")
    func sidecarCatalogRoundTrip() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kestrel-cat-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("catalog.sqlite")

        let catalog = try SidecarCatalog(databaseURL: dbURL)
        try await catalog.saveState(assetID: "shot-1", pickState: .picked, sharpnessScore: 88.5, speciesLabel: "Falco sparverius")
        try await catalog.saveState(
            assetID: "shot-1",
            pickState: .picked,
            sharpnessUpdate: .unchanged,
            speciesUpdate: .set(nil)
        )

        let subset = try await catalog.loadStates(for: ["shot-1"])
        #expect(subset["shot-1"]?.pickState == .picked)
        #expect(subset["shot-1"]?.sharpnessScore == 88.5)
        #expect(subset["shot-1"]?.speciesLabel == nil)
    }

    @Test("FolderScanner and EXIFExtractor handle portrait orientation and EXIF headers")
    func folderScannerAndEXIF() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kestrel-scan-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let imgURL = dir.appendingPathComponent("bird_01.jpg")
        try writeSyntheticJPEG(to: imgURL, width: 256, height: 192, sharpPattern: true, orientation: 6)

        let scanned = try await FolderScanner().scan(folderURL: dir)
        #expect(scanned.count == 1)
        #expect(scanned[0].metadata.pixelWidth == 192)
        #expect(scanned[0].metadata.pixelHeight == 256)
    }
}

func writeSyntheticJPEG(to url: URL, width: Int, height: Int, sharpPattern: Bool, orientation: Int = 1) throws {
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
        throw SyntheticImageTestError.creationFailed
    }
    let props: [CFString: Any] = [
        kCGImagePropertyOrientation: orientation,
        kCGImagePropertyTIFFDictionary: [
            kCGImagePropertyTIFFModel: "KestrelTestCam",
            kCGImagePropertyTIFFOrientation: orientation
        ],
        kCGImagePropertyExifDictionary: [
            kCGImagePropertyExifFocalLength: 400.0,
            kCGImagePropertyExifFNumber: 5.6,
            kCGImagePropertyExifExposureTime: 0.001,
            kCGImagePropertyExifISOSpeedRatings: [800]
        ]
    ]
    CGImageDestinationAddImage(dest, cgImage, props as CFDictionary)
    guard CGImageDestinationFinalize(dest) else {
        throw SyntheticImageTestError.creationFailed
    }
}
#endif
