import CoreGraphics
import Foundation
import ImageIO
import KestrelCore

/// Errors raised while generating a disk-backed deep-zoom panorama tile pyramid.
public enum PanoramaTilePyramidError: Error, LocalizedError, Sendable {
    case invalidSourceDimensions(width: Int, height: Int)
    case directoryCreationFailed(URL, String)
    case contextCreationFailed(width: Int, height: Int)
    case cropFailed(col: Int, row: Int)
    case tileReadFailed(URL)
    case tileEncodingFailed(URL)
    case manifestWriteFailed(URL, String)

    public var errorDescription: String? {
        switch self {
        case let .invalidSourceDimensions(width, height):
            return "Cannot build panorama tile pyramid from invalid dimensions (\(width) × \(height))."
        case let .directoryCreationFailed(url, reason):
            return "Failed to create tile pyramid directory at \(url.path): \(reason)"
        case let .contextCreationFailed(width, height):
            return "Failed to allocate Display P3 bitmap context (\(width) × \(height)) for panorama tile."
        case let .cropFailed(col, row):
            return "Failed to crop source panorama region for tile (\(col), \(row))."
        case let .tileReadFailed(url):
            return "Failed to read child panorama tile at \(url.path)."
        case let .tileEncodingFailed(url):
            return "Failed to encode JPEG panorama tile at \(url.path)."
        case let .manifestWriteFailed(url, reason):
            return "Failed to write tile pyramid manifest at \(url.path): \(reason)"
        }
    }
}

/// Disk-backed deep-zoom JPEG tile pyramid generator for ultra-wide panoramas.
///
/// Slices full-resolution `CGImage` panorama masters into bounded `1024 × 1024` Display P3
/// RGB tiles across progressively halved mip levels (`L0` native `1:1` down to a compact
/// overview fitting within `2048 px`), keeping peak memory usage low and enabling crisp
/// 120 Hz Metal tiled deep-zoom inspection per Apple's Human Interface Guidelines
/// (https://developer.apple.com/design/human-interface-guidelines).
public enum PanoramaTilePyramid {
    /// Maximum longest-edge dimension for the coarsest overview mip level (`2,048 px`).
    public static let maxOverviewDimension: Int = 2_048

    /// Default square tile edge dimension in pixels (`1,024 px`).
    public static let defaultTileSize: Int = 1_024

    /// Default JPEG encoding quality for Display P3 tiles (`0.92`).
    public static let defaultJPEGQuality: Double = 0.92

    /// Canonical UTI string for JPEG tile encoding without requiring `UniformTypeIdentifiers` linkage.
    private static var jpegUTI: CFString { "public.jpeg" as CFString }

    /// Uncached `ImageIO` source options preventing decoded tile caches from accumulating in RAM.
    private static var uncachedSourceOptions: CFDictionary {
        [kCGImageSourceShouldCache: false] as CFDictionary
    }

    /// Generates a complete disk-backed Display P3 deep-zoom tile pyramid and writes `manifest.json` last.
    ///
    /// Level `0` encodes `source` directly in `tileSize × tileSize` opaque RGB JPEG tiles inside
    /// `autoreleasepool` scopes. Each coarser level `L{k+1}` composites its corresponding `2 × 2`
    /// child tiles from `L{k}` (loaded with `kCGImageSourceShouldCache: false`), keeping peak RAM
    /// under ~40 MB even for 65K-wide panoramas. `manifest.json` is written atomically only after
    /// all tile levels finish so incomplete directories are never mistaken for valid pyramids.
    ///
    /// Args:
    ///   source: Full-resolution stitched panorama `CGImage`.
    ///   directory: Destination root directory for `manifest.json` and `tiles/L<level>/<col>_<row>.jpg`.
    ///   tileSize: Square tile edge size in pixels (clamped to `>= 128`, default `1_024`).
    ///   jpegQuality: Lossy JPEG compression quality clamped to `[0.1, 1.0]` (default `0.92`).
    ///
    /// Returns:
    ///   The written `PanoramaTilePyramidManifest` describing the complete pyramid.
    ///
    /// Throws:
    ///   `CancellationError` if the enclosing task is cancelled, or `PanoramaTilePyramidError` if
    ///   source dimensions are invalid or directory/tile/manifest I/O fails. Partial `tiles/`
    ///   directories are removed automatically on error or cancellation.
    public static func buildPyramid(
        from source: CGImage,
        into directory: URL,
        tileSize: Int = 1_024,
        jpegQuality: Double = 0.92
    ) throws -> PanoramaTilePyramidManifest {
        try Task.checkCancellation()
        let width = source.width
        let height = source.height
        guard width >= 1, height >= 1 else {
            throw PanoramaTilePyramidError.invalidSourceDimensions(width: width, height: height)
        }

        let resolvedTileSize = max(128, tileSize)
        let clampedQuality = min(1.0, max(0.1, jpegQuality))
        let levelCount = computeLevelCount(width: width, height: height)

        let manifest = PanoramaTilePyramidManifest(
            width: width,
            height: height,
            tileSize: resolvedTileSize,
            levelCount: levelCount,
            colorSpaceName: "displayP3",
            fileExtension: "jpg"
        )

        let fileManager = FileManager.default
        let tilesRoot = directory.appendingPathComponent("tiles", isDirectory: true)
        let colorSpace = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ).rawValue
        let destinationProperties: CFDictionary = [
            kCGImageDestinationLossyCompressionQuality: clampedQuality,
            kCGImagePropertyColorModel: kCGImagePropertyColorModelRGB
        ] as CFDictionary

        do {
            // Ensure level-0 tile directory exists and encode native 1:1 tiles directly from `source`.
            let l0 = manifest.levelDimensions(level: 0)
            try createTileDirectory(forLevel: 0, in: directory, fileManager: fileManager)

            for row in 0..<l0.rows {
                for col in 0..<l0.cols {
                    try Task.checkCancellation()
                    try autoreleasepool {
                        let x = col * resolvedTileSize
                        let y = row * resolvedTileSize
                        let tileW = min(l0.width - x, resolvedTileSize)
                        let tileH = min(l0.height - y, resolvedTileSize)
                        let cropRect = CGRect(x: x, y: y, width: tileW, height: tileH)

                        guard let cropped = source.cropping(to: cropRect) else {
                            throw PanoramaTilePyramidError.cropFailed(col: col, row: row)
                        }
                        guard let ctx = makeOpaqueTileContext(
                            width: tileW,
                            height: tileH,
                            colorSpace: colorSpace,
                            bitmapInfo: bitmapInfo,
                            interpolationQuality: .none
                        ) else {
                            throw PanoramaTilePyramidError.contextCreationFailed(width: tileW, height: tileH)
                        }

                        ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: tileW, height: tileH))
                        guard let tileImage = ctx.makeImage() else {
                            throw PanoramaTilePyramidError.contextCreationFailed(width: tileW, height: tileH)
                        }

                        let tileURL = manifest.tileFileURL(in: directory, level: 0, col: col, row: row)
                        try writeJPEG(tileImage, to: tileURL, properties: destinationProperties)
                    }
                }
            }

            // Composite each coarser level L{k+1} from its 2x2 child tiles in L{k} to keep peak RAM bounded.
            for level in 1..<levelCount {
                try Task.checkCancellation()
                let child = manifest.levelDimensions(level: level - 1)
                let parent = manifest.levelDimensions(level: level)
                try createTileDirectory(forLevel: level, in: directory, fileManager: fileManager)

                for row in 0..<parent.rows {
                    for col in 0..<parent.cols {
                        try Task.checkCancellation()
                        try autoreleasepool {
                            let px0 = col * resolvedTileSize
                            let px1 = min(parent.width, px0 + resolvedTileSize)
                            let py0 = row * resolvedTileSize
                            let py1 = min(parent.height, py0 + resolvedTileSize)
                            let parentTileW = px1 - px0
                            let parentTileH = py1 - py0

                            guard let ctx = makeOpaqueTileContext(
                                width: parentTileW,
                                height: parentTileH,
                                colorSpace: colorSpace,
                                bitmapInfo: bitmapInfo,
                                interpolationQuality: .high
                            ) else {
                                throw PanoramaTilePyramidError.contextCreationFailed(width: parentTileW, height: parentTileH)
                            }

                            let cColStart = max(0, min(child.cols - 1, (px0 * 2) / resolvedTileSize))
                            let cColEnd = max(cColStart, min(child.cols - 1, max(0, (px1 * 2 - 1) / resolvedTileSize)))
                            let cRowStart = max(0, min(child.rows - 1, (py0 * 2) / resolvedTileSize))
                            let cRowEnd = max(cRowStart, min(child.rows - 1, max(0, (py1 * 2 - 1) / resolvedTileSize)))

                            for cRow in cRowStart...cRowEnd {
                                for cCol in cColStart...cColEnd {
                                    let childURL = manifest.tileFileURL(in: directory, level: level - 1, col: cCol, row: cRow)
                                    guard let imgSource = CGImageSourceCreateWithURL(childURL as CFURL, uncachedSourceOptions),
                                          let childImage = CGImageSourceCreateImageAtIndex(imgSource, 0, uncachedSourceOptions) else {
                                        throw PanoramaTilePyramidError.tileReadFailed(childURL)
                                    }

                                    let cx0 = cCol * resolvedTileSize
                                    let cx1 = min(child.width, cx0 + resolvedTileSize)
                                    let cy0 = cRow * resolvedTileSize
                                    let cy1 = min(child.height, cy0 + resolvedTileSize)

                                    // Map exact 0.5x scale across interior boundaries while snapping the
                                    // rightmost/bottommost edge of odd-sized levels to fill the full pixel.
                                    let destX0 = Double(cx0) * 0.5 - Double(px0)
                                    let destX1 = (cx1 == child.width)
                                        ? Double(parent.width - px0)
                                        : (Double(cx1) * 0.5 - Double(px0))
                                    let destY0 = Double(cy0) * 0.5 - Double(py0)
                                    let destY1 = (cy1 == child.height)
                                        ? Double(parent.height - py0)
                                        : (Double(cy1) * 0.5 - Double(py0))

                                    // Convert top-left pixel coordinates into CGContext bottom-left coordinates.
                                    let destRect = CGRect(
                                        x: destX0,
                                        y: Double(parentTileH) - destY1,
                                        width: max(0.5, destX1 - destX0),
                                        height: max(0.5, destY1 - destY0)
                                    )
                                    ctx.draw(childImage, in: destRect)
                                }
                            }

                            guard let tileImage = ctx.makeImage() else {
                                throw PanoramaTilePyramidError.contextCreationFailed(width: parentTileW, height: parentTileH)
                            }

                            let tileURL = manifest.tileFileURL(in: directory, level: level, col: col, row: row)
                            try writeJPEG(tileImage, to: tileURL, properties: destinationProperties)
                        }
                    }
                }
            }

            try Task.checkCancellation()

            // Write manifest.json atomically last so partial directories never appear complete.
            let manifestURL = directory.appendingPathComponent("manifest.json", isDirectory: false)
            do {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                let data = try encoder.encode(manifest)
                try data.write(to: manifestURL, options: .atomic)
            } catch {
                throw PanoramaTilePyramidError.manifestWriteFailed(manifestURL, error.localizedDescription)
            }

            return manifest
        } catch {
            try? fileManager.removeItem(at: tilesRoot)
            throw error
        }
    }

    /// Asynchronously generates a deep-zoom Display P3 tile pyramid off `@MainActor`, propagating
    /// structured task cancellation and cleaning up any partial `tiles/` directory on failure.
    ///
    /// Args:
    ///   source: Full-resolution stitched panorama `CGImage`.
    ///   directory: Destination root directory for `manifest.json` and `tiles/L<level>/<col>_<row>.jpg`.
    ///   tileSize: Square tile edge size in pixels (clamped to `>= 128`, default `1_024`).
    ///   jpegQuality: Lossy JPEG compression quality clamped to `[0.1, 1.0]` (default `0.92`).
    ///
    /// Returns:
    ///   The written `PanoramaTilePyramidManifest` describing the complete pyramid.
    ///
    /// Throws:
    ///   `CancellationError` if cancelled, or `PanoramaTilePyramidError` on invalid input or I/O failure.
    public static func buildPyramidAsync(
        from source: CGImage,
        into directory: URL,
        tileSize: Int = 1_024,
        jpegQuality: Double = 0.92
    ) async throws -> PanoramaTilePyramidManifest {
        try Task.checkCancellation()
        let task = Task.detached(priority: .userInitiated) {
            try buildPyramid(
                from: source,
                into: directory,
                tileSize: tileSize,
                jpegQuality: jpegQuality
            )
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Validates that `directory` contains a readable `manifest.json` along with root `L0` and overview tiles.
    ///
    /// Args:
    ///   directory: Candidate tile pyramid root directory.
    ///
    /// Returns:
    ///   `true` when `manifest.json` parses cleanly with positive geometry and both origin `L0`
    ///   and coarsest overview tiles exist.
    public static func validate(directory: URL) -> Bool {
        guard let manifest = PanoramaTilePyramidManifest.load(from: directory),
              manifest.width > 0,
              manifest.height > 0,
              manifest.tileSize > 0,
              manifest.levelCount > 0 else {
            return false
        }
        let fm = FileManager.default
        let l0Origin = manifest.tileFileURL(in: directory, level: 0, col: 0, row: 0)
        let overviewOrigin = manifest.tileFileURL(
            in: directory,
            level: max(0, manifest.levelCount - 1),
            col: 0,
            row: 0
        )
        return fm.fileExists(atPath: l0Origin.path) && fm.fileExists(atPath: overviewOrigin.path)
    }

    // MARK: - Private Helpers

    private static func computeLevelCount(width: Int, height: Int) -> Int {
        var lw = width
        var lh = height
        var count = 1
        while max(lw, lh) > maxOverviewDimension {
            lw = max(1, (lw + 1) / 2)
            lh = max(1, (lh + 1) / 2)
            count += 1
        }
        return count
    }

    private static func createTileDirectory(
        forLevel level: Int,
        in root: URL,
        fileManager: FileManager
    ) throws {
        let levelDir = root
            .appendingPathComponent("tiles", isDirectory: true)
            .appendingPathComponent("L\(level)", isDirectory: true)
        do {
            try fileManager.createDirectory(at: levelDir, withIntermediateDirectories: true)
        } catch {
            throw PanoramaTilePyramidError.directoryCreationFailed(levelDir, error.localizedDescription)
        }
    }

    private static func makeOpaqueTileContext(
        width: Int,
        height: Int,
        colorSpace: CGColorSpace,
        bitmapInfo: UInt32,
        interpolationQuality: CGInterpolationQuality
    ) -> CGContext? {
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }
        // Pre-fill with Kestrel's neutral dark canvas tone (#1E1E20) so un-cropped panorama corners
        // blend cleanly instead of retaining uninitialized or pure-black backing bytes.
        ctx.setFillColor(red: 0.118, green: 0.118, blue: 0.125, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.interpolationQuality = interpolationQuality
        return ctx
    }

    private static func writeJPEG(
        _ image: CGImage,
        to url: URL,
        properties: CFDictionary
    ) throws {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, jpegUTI, 1, nil) else {
            throw PanoramaTilePyramidError.tileEncodingFailed(url)
        }
        CGImageDestinationAddImage(destination, image, properties)
        guard CGImageDestinationFinalize(destination) else {
            throw PanoramaTilePyramidError.tileEncodingFailed(url)
        }
    }
}
