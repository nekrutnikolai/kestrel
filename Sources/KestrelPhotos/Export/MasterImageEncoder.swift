import CoreGraphics
import Foundation
import ImageIO
import KestrelCore
import UniformTypeIdentifiers
import os

/// Output description produced after encoding a `MergedMasterExportItem` to disk.
public struct EncodedMasterResult: Sendable {
    /// Final written file URL (extension reflects the actual encoded format).
    public let url: URL
    /// Actual Uniform Type Identifier written to `url`.
    public let utType: UTType
    /// `true` when the encoder fell back from the requested container (e.g., 10-bit HEIC to 8-bit HEIC or JPEG).
    public let didFallbackFormat: Bool

    /// Creates an encoded master result descriptor.
    ///
    /// Args:
    ///   url: Destination file URL containing the encoded image bytes.
    ///   utType: Actual Uniform Type Identifier of the written file.
    ///   didFallbackFormat: Whether a fallback encoder path was used.
    public init(url: URL, utType: UTType, didFallbackFormat: Bool) {
        self.url = url
        self.utType = utType
        self.didFallbackFormat = didFallbackFormat
    }
}

/// Encodes merged Focus Stack and Panorama masters with inherited EXIF/TIFF/GPS and IPTC metadata.
///
/// Uses Apple `ImageIO` (`CGImageDestination`) in Display P3 color space to preserve visual fidelity
/// consistent with Apple's Human Interface Guidelines
/// (https://developer.apple.com/design/human-interface-guidelines), and supports:
/// - `.heif10Bit`: `UTType.heic` with Display P3 color space and clean 8-bit HEIC / JPEG / LZW TIFF
///   fallback for images within `maxHEICDimension` (`16,384 px`), or direct lossless 16-bit Display P3
///   LZW TIFF encoding for ultra-wide panoramas exceeding `maxHEICDimension`.
/// - `.tiff16Bit`: `UTType.tiff` with lossless LZW compression.
/// - `.jpegFull`: `UTType.jpeg` at `0.96` compression quality within `maxJPEGDimension` (`65,535 px`).
public enum MasterImageEncoder {
    /// Maximum pixel dimension supported by Apple Silicon hardware HEVC/HEIF (`AppleAVE2`) containers.
    ///
    /// Images whose longest edge exceeds this ceiling bypass HEIC encoding and route directly to
    /// lossless 16-bit Display P3 LZW TIFF so Apple Photos ingest never receives a corrupt container.
    public static let maxHEICDimension: Int = 16_384

    /// Maximum pixel dimension supported by JPEG SOF0 `UInt16` frame headers.
    public static let maxJPEGDimension: Int = 65_535

    private static let tiffCompressionLZW = 5
    private static let heicCompressionQuality: Double = 0.94
    private static let jpegCompressionQuality: Double = 0.96

    /// Returns the preferred lowercase filename extension for an `ExportMasterFormat`.
    ///
    /// Args:
    ///   format: Target export master format.
    ///
    /// Returns:
    ///   File extension string without leading dot (`"heic"`, `"tiff"`, or `"jpg"`).
    public static func fileExtension(for format: ExportMasterFormat) -> String {
        switch format {
        case .heif10Bit: return "heic"
        case .tiff16Bit: return "tiff"
        case .jpegFull: return "jpg"
        }
    }

    /// Encodes a `MergedMasterExportItem` to disk with full EXIF/TIFF/GPS inheritance and IPTC metadata.
    ///
    /// Note:
    ///   - For `.heif10Bit` masters whose longest edge is within `maxHEICDimension` (`16,384 px`), the
    ///     encoder attempts 10-bit Display P3 HEIC, then falls back through 8-bit Display P3 HEIC,
    ///     full-quality JPEG, and lossless LZW TIFF if any destination fails or produces an invalid
    ///     container.
    ///   - For `.heif10Bit` ultra-wide masters exceeding `maxHEICDimension`, the encoder bypasses HEIC
    ///     and lossy 8-bit JPEG downconversion and writes lossless 16-bit Display P3 LZW TIFF directly
    ///     (falling back to full-quality JPEG if TIFF fails and dimensions fit within `maxJPEGDimension`).
    ///   - The returned file URL extension always matches the actual finalized container `UTType`.
    ///
    /// Args:
    ///   item: Merged master payload containing the `CGImage`, title, keywords, caption, and optional reference asset.
    ///   format: Requested `ExportMasterFormat`.
    ///   destinationURL: Preferred destination file URL (parent directory must already exist).
    ///
    /// Returns:
    ///   An `EncodedMasterResult` describing the final written file URL and actual `UTType`.
    ///
    /// Throws:
    ///   `LibraryExportError.encodingFailed` if all encoder attempts fail.
    public static func encode(
        _ item: MergedMasterExportItem,
        format: ExportMasterFormat,
        destinationURL: URL
    ) throws -> EncodedMasterResult {
        let baseMetadata = buildImageProperties(for: item)
        let maxDimension = max(item.cgImage.width, item.cgImage.height)

        switch format {
        case .heif10Bit:
            if maxDimension <= maxHEICDimension {
                let heicURL = replacingExtension(of: destinationURL, with: "heic")
                // Primary attempt: Display P3 preserving or promoting bit depth for 10-bit HEIC.
                let wrotePrimary: Bool = autoreleasepool {
                    let primaryImage = prepareDisplayP3Image(from: item.cgImage, targetBitsPerComponent: 16, allowAlpha: false)
                        ?? item.cgImage
                    return writeImage(
                        primaryImage,
                        to: heicURL,
                        utType: .heic,
                        properties: merging(baseMetadata, extra: [
                            kCGImageDestinationLossyCompressionQuality: heicCompressionQuality,
                            kCGImagePropertyPixelWidth: primaryImage.width,
                            kCGImagePropertyPixelHeight: primaryImage.height
                        ])
                    )
                }
                if wrotePrimary {
                    return EncodedMasterResult(url: heicURL, utType: .heic, didFallbackFormat: false)
                }

                // Fallback 1: 8-bit Display P3 HEIC (handles environments rejecting 16-bit/float HEIC input).
                let wroteHEIC8: Bool = autoreleasepool {
                    let heic8Image = prepareDisplayP3Image(from: item.cgImage, targetBitsPerComponent: 8, allowAlpha: false)
                        ?? item.cgImage
                    return writeImage(
                        heic8Image,
                        to: heicURL,
                        utType: .heic,
                        properties: merging(baseMetadata, extra: [
                            kCGImageDestinationLossyCompressionQuality: heicCompressionQuality,
                            kCGImagePropertyPixelWidth: heic8Image.width,
                            kCGImagePropertyPixelHeight: heic8Image.height
                        ])
                    )
                }
                if wroteHEIC8 {
                    return EncodedMasterResult(url: heicURL, utType: .heic, didFallbackFormat: true)
                }

                // Fallback 2: Full-quality JPEG.
                let jpegURL = replacingExtension(of: destinationURL, with: "jpg")
                let wroteJPEG: Bool = autoreleasepool {
                    let jpegImage = prepareDisplayP3Image(from: item.cgImage, targetBitsPerComponent: 8, allowAlpha: false)
                        ?? item.cgImage
                    return writeImage(
                        jpegImage,
                        to: jpegURL,
                        utType: .jpeg,
                        properties: merging(baseMetadata, extra: [
                            kCGImageDestinationLossyCompressionQuality: jpegCompressionQuality,
                            kCGImagePropertyPixelWidth: jpegImage.width,
                            kCGImagePropertyPixelHeight: jpegImage.height
                        ])
                    )
                }
                if wroteJPEG {
                    return EncodedMasterResult(url: jpegURL, utType: .jpeg, didFallbackFormat: true)
                }

                // Fallback 3: Lossless 16-bit LZW TIFF.
                let tiffFallbackURL = replacingExtension(of: destinationURL, with: "tiff")
                if writeLosslessTIFF(item.cgImage, to: tiffFallbackURL, baseMetadata: baseMetadata, promoteDisplayP3: true) {
                    return EncodedMasterResult(url: tiffFallbackURL, utType: .tiff, didFallbackFormat: true)
                }

                throw LibraryExportError.encodingFailed(
                    title: item.title,
                    format: format,
                    reason: "HEIC (10-bit and 8-bit), JPEG, and TIFF ImageIO destinations all failed to finalize."
                )
            } else {
                // Ultra-wide master (> 16,384 px): bypass hardware-capped HEIC and lossy 8-bit JPEG
                // downconversion and write lossless 16-bit Display P3 LZW TIFF directly.
                let tiffURL = replacingExtension(of: destinationURL, with: "tiff")
                if writeLosslessTIFF(item.cgImage, to: tiffURL, baseMetadata: baseMetadata, promoteDisplayP3: true) {
                    return EncodedMasterResult(url: tiffURL, utType: .tiff, didFallbackFormat: true)
                }

                // Secondary fallback: full-quality JPEG when within JPEG SOF0 65,535 px bounds.
                if maxDimension <= maxJPEGDimension {
                    let jpegURL = replacingExtension(of: destinationURL, with: "jpg")
                    let wroteJPEG: Bool = autoreleasepool {
                        let jpegImage = prepareDisplayP3Image(from: item.cgImage, targetBitsPerComponent: 8, allowAlpha: false)
                            ?? item.cgImage
                        return writeImage(
                            jpegImage,
                            to: jpegURL,
                            utType: .jpeg,
                            properties: merging(baseMetadata, extra: [
                                kCGImageDestinationLossyCompressionQuality: jpegCompressionQuality,
                                kCGImagePropertyPixelWidth: jpegImage.width,
                                kCGImagePropertyPixelHeight: jpegImage.height
                            ])
                        )
                    }
                    if wroteJPEG {
                        return EncodedMasterResult(url: jpegURL, utType: .jpeg, didFallbackFormat: true)
                    }
                }

                throw LibraryExportError.encodingFailed(
                    title: item.title,
                    format: format,
                    reason: "Ultra-wide lossless LZW TIFF and fallback JPEG ImageIO destinations failed to finalize."
                )
            }

        case .tiff16Bit:
            let tiffURL = replacingExtension(of: destinationURL, with: "tiff")
            var convertedPrimary = false
            let wrotePrimary: Bool = autoreleasepool {
                let tiffImage = prepareDisplayP3Image(from: item.cgImage, targetBitsPerComponent: 16, allowAlpha: true)
                    ?? item.cgImage
                convertedPrimary = tiffImage !== item.cgImage
                let tiffProps = addingTIFFCompression(tiffCompressionLZW, to: merging(baseMetadata, extra: [
                    kCGImagePropertyPixelWidth: tiffImage.width,
                    kCGImagePropertyPixelHeight: tiffImage.height
                ]))
                return writeImage(tiffImage, to: tiffURL, utType: .tiff, properties: tiffProps)
            }
            if wrotePrimary {
                return EncodedMasterResult(url: tiffURL, utType: .tiff, didFallbackFormat: false)
            }

            // Fallback: original CGImage with lossless LZW TIFF compression.
            let wroteFallback: Bool = autoreleasepool {
                let origProps = addingTIFFCompression(tiffCompressionLZW, to: merging(baseMetadata, extra: [
                    kCGImagePropertyPixelWidth: item.cgImage.width,
                    kCGImagePropertyPixelHeight: item.cgImage.height
                ]))
                return writeImage(item.cgImage, to: tiffURL, utType: .tiff, properties: origProps)
            }
            if wroteFallback {
                return EncodedMasterResult(url: tiffURL, utType: .tiff, didFallbackFormat: convertedPrimary)
            }

            throw LibraryExportError.encodingFailed(
                title: item.title,
                format: format,
                reason: "Lossless LZW TIFF ImageIO destination failed to finalize."
            )

        case .jpegFull:
            if maxDimension <= maxJPEGDimension {
                let jpegURL = replacingExtension(of: destinationURL, with: "jpg")
                let wroteJPEG: Bool = autoreleasepool {
                    let jpegImage = prepareDisplayP3Image(from: item.cgImage, targetBitsPerComponent: 8, allowAlpha: false)
                        ?? item.cgImage
                    return writeImage(
                        jpegImage,
                        to: jpegURL,
                        utType: .jpeg,
                        properties: merging(baseMetadata, extra: [
                            kCGImageDestinationLossyCompressionQuality: jpegCompressionQuality,
                            kCGImagePropertyPixelWidth: jpegImage.width,
                            kCGImagePropertyPixelHeight: jpegImage.height
                        ])
                    )
                }
                if wroteJPEG {
                    return EncodedMasterResult(url: jpegURL, utType: .jpeg, didFallbackFormat: false)
                }
            }

            // Fallback: Lossless 16-bit LZW TIFF for ultra-wide panoramas exceeding JPEG's 65,535 px bound.
            let tiffFallbackURL = replacingExtension(of: destinationURL, with: "tiff")
            if writeLosslessTIFF(item.cgImage, to: tiffFallbackURL, baseMetadata: baseMetadata, promoteDisplayP3: true) {
                return EncodedMasterResult(url: tiffFallbackURL, utType: .tiff, didFallbackFormat: true)
            }

            throw LibraryExportError.encodingFailed(
                title: item.title,
                format: format,
                reason: "JPEG and fallback TIFF ImageIO destinations failed to finalize."
            )
        }
    }

    /// Constructs the ImageIO metadata dictionary containing inherited EXIF/TIFF/GPS and IPTC fields.
    ///
    /// Args:
    ///   item: Merged master payload whose metadata and reference asset are serialized.
    ///
    /// Returns:
    ///   A dictionary suitable for passing to `CGImageDestinationAddImage`.
    public static func buildImageProperties(for item: MergedMasterExportItem) -> [CFString: Any] {
        var root: [CFString: Any] = [
            kCGImagePropertyOrientation: 1
        ]

        let meta = item.referenceAsset?.metadata
        var tiff: [CFString: Any] = [
            kCGImagePropertyTIFFSoftware: "Kestrel"
        ]
        var exif: [CFString: Any] = [
            kCGImagePropertyExifPixelXDimension: item.cgImage.width,
            kCGImagePropertyExifPixelYDimension: item.cgImage.height
        ]

        if let meta {
            if let make = meta.cameraMake, !make.isEmpty {
                tiff[kCGImagePropertyTIFFMake] = make
            }
            if let model = meta.cameraModel, !model.isEmpty {
                tiff[kCGImagePropertyTIFFModel] = model
            }
            if let captureDate = meta.captureDate {
                let exifDate = formatEXIFDateTime(captureDate)
                let subsec = formatSubseconds(captureDate)
                let offset = formatTimezoneOffset(for: captureDate)
                tiff[kCGImagePropertyTIFFDateTime] = exifDate
                exif[kCGImagePropertyExifDateTimeOriginal] = exifDate
                exif[kCGImagePropertyExifSubsecTimeOriginal] = subsec
                exif[kCGImagePropertyExifOffsetTimeOriginal] = offset
                exif[kCGImagePropertyExifOffsetTime] = offset
            }
            if let focalLength = meta.focalLengthMM, focalLength.isFinite, focalLength > 0 {
                exif[kCGImagePropertyExifFocalLength] = focalLength
            }
            if let focal35 = meta.focalLength35mmEquivalent, focal35.isFinite, focal35 > 0 {
                exif[kCGImagePropertyExifFocalLenIn35mmFilm] = Int(focal35.rounded())
            }
            if let aperture = meta.apertureFNumber, aperture.isFinite, aperture > 0 {
                exif[kCGImagePropertyExifFNumber] = aperture
            }
            if let shutter = meta.shutterSpeedSeconds, shutter.isFinite, shutter > 0 {
                exif[kCGImagePropertyExifExposureTime] = shutter
            }
            if let iso = meta.iso, iso > 0 {
                exif[kCGImagePropertyExifISOSpeedRatings] = [iso]
            }
            if let lens = meta.lensModel, !lens.isEmpty {
                exif[kCGImagePropertyExifLensModel] = lens
            }
            if let lat = meta.latitude, let lon = meta.longitude, lat.isFinite, lon.isFinite {
                var gps: [CFString: Any] = [
                    kCGImagePropertyGPSLatitude: abs(lat),
                    kCGImagePropertyGPSLatitudeRef: lat >= 0 ? "N" : "S",
                    kCGImagePropertyGPSLongitude: abs(lon),
                    kCGImagePropertyGPSLongitudeRef: lon >= 0 ? "E" : "W"
                ]
                if let gpsDate = meta.gpsTimestamp {
                    gps[kCGImagePropertyGPSDateStamp] = formatUTCDateStamp(gpsDate)
                    gps[kCGImagePropertyGPSTimeStamp] = formatUTCTimeStamp(gpsDate)
                }
                root[kCGImagePropertyGPSDictionary] = gps
            }
        }

        root[kCGImagePropertyTIFFDictionary] = tiff
        root[kCGImagePropertyExifDictionary] = exif

        var iptc: [CFString: Any] = [:]
        let keywords = XMPSidecarWriter.normalizedKeywords(
            speciesLabel: item.referenceAsset?.speciesLabel,
            additionalKeywords: item.keywords
        )
        if !keywords.isEmpty {
            iptc[kCGImagePropertyIPTCKeywords] = keywords
        }
        let resolvedCaption = resolveCaption(for: item)
        if !resolvedCaption.isEmpty {
            iptc[kCGImagePropertyIPTCCaptionAbstract] = resolvedCaption
        }
        let trimmedTitle = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTitle.isEmpty {
            iptc[kCGImagePropertyIPTCObjectName] = trimmedTitle
        }
        if !iptc.isEmpty {
            root[kCGImagePropertyIPTCDictionary] = iptc
        }

        return root
    }

    // MARK: - Private Helpers

    private static func resolveCaption(for item: MergedMasterExportItem) -> String {
        if let caption = item.caption?.trimmingCharacters(in: .whitespacesAndNewlines), !caption.isEmpty {
            return caption
        }
        var parts: [String] = []
        let trimmedTitle = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTitle.isEmpty {
            parts.append(trimmedTitle)
        }
        if let species = item.referenceAsset?.speciesLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
           !species.isEmpty {
            parts.append(species)
        }
        return parts.joined(separator: " — ")
    }

    private static func writeLosslessTIFF(
        _ cgImage: CGImage,
        to url: URL,
        baseMetadata: [CFString: Any],
        promoteDisplayP3: Bool
    ) -> Bool {
        var converted = false
        if promoteDisplayP3 {
            let wrotePromoted: Bool = autoreleasepool {
                let tiffImage = prepareDisplayP3Image(from: cgImage, targetBitsPerComponent: 16, allowAlpha: true)
                    ?? cgImage
                converted = tiffImage !== cgImage
                let tiffProps = addingTIFFCompression(tiffCompressionLZW, to: merging(baseMetadata, extra: [
                    kCGImagePropertyPixelWidth: tiffImage.width,
                    kCGImagePropertyPixelHeight: tiffImage.height
                ]))
                return writeImage(tiffImage, to: url, utType: .tiff, properties: tiffProps)
            }
            if wrotePromoted {
                return true
            }
            if !converted {
                return false
            }
        }

        return autoreleasepool {
            let origProps = addingTIFFCompression(tiffCompressionLZW, to: merging(baseMetadata, extra: [
                kCGImagePropertyPixelWidth: cgImage.width,
                kCGImagePropertyPixelHeight: cgImage.height
            ]))
            return writeImage(cgImage, to: url, utType: .tiff, properties: origProps)
        }
    }

    private static func writeImage(
        _ cgImage: CGImage,
        to url: URL,
        utType: UTType,
        properties: [CFString: Any]
    ) -> Bool {
        let ext = url.pathExtension.isEmpty ? "tmp" : url.pathExtension
        let stagedURL = url.deletingLastPathComponent()
            .appendingPathComponent(".kestrel-enc-\(UUID().uuidString).\(ext)")
        let fm = FileManager.default
        defer {
            if fm.fileExists(atPath: stagedURL.path) {
                try? fm.removeItem(at: stagedURL)
            }
        }

        guard let destination = CGImageDestinationCreateWithURL(
            stagedURL as CFURL,
            utType.identifier as CFString,
            1,
            nil
        ) else {
            return false
        }
        CGImageDestinationAddImage(destination, cgImage, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            return false
        }

        // Verify the finalized container actually contains a decodable image with non-zero dimensions.
        // Hardware HEIC encoders above hardware dimension limits can return true from finalize while
        // producing a corrupt 0 x 0 container.
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let imageSource = CGImageSourceCreateWithURL(stagedURL as CFURL, sourceOptions as CFDictionary),
              CGImageSourceGetCount(imageSource) > 0,
              let writtenProperties = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as NSDictionary?,
              let pixelWidth = (writtenProperties[kCGImagePropertyPixelWidth as String] as? NSNumber)?.intValue,
              let pixelHeight = (writtenProperties[kCGImagePropertyPixelHeight as String] as? NSNumber)?.intValue,
              pixelWidth > 0,
              pixelHeight > 0 else {
            return false
        }

        do {
            if fm.fileExists(atPath: url.path) {
                _ = try fm.replaceItemAt(url, withItemAt: stagedURL)
            } else {
                try fm.moveItem(at: stagedURL, to: url)
            }
            return true
        } catch {
            return false
        }
    }

    private static func hasAlphaChannel(_ image: CGImage) -> Bool {
        image.alphaInfo != .none && image.alphaInfo != .noneSkipFirst && image.alphaInfo != .noneSkipLast
    }

    private static func prepareDisplayP3Image(
        from source: CGImage,
        targetBitsPerComponent: Int,
        allowAlpha: Bool
    ) -> CGImage? {
        guard let displayP3 = CGColorSpace(name: CGColorSpace.displayP3) else {
            return nil
        }

        let sourceHasAlpha = hasAlphaChannel(source)
        // Preserve source directly when color space, bit depth, and alpha contract already match.
        if source.colorSpace?.name == CGColorSpace.displayP3,
           source.bitsPerComponent == targetBitsPerComponent {
            if allowAlpha || !sourceHasAlpha {
                return source
            }
        }

        let width = source.width
        let height = source.height
        guard width > 0, height > 0 else { return nil }

        // Match source alpha instead of promoting opaque RGB images to RGBA (+33% disk bloat).
        let includeAlpha = allowAlpha && sourceHasAlpha
        let alphaInfo: CGImageAlphaInfo = includeAlpha ? .premultipliedLast : .noneSkipLast
        let bitmapInfo: CGBitmapInfo
        if targetBitsPerComponent == 16 {
            bitmapInfo = CGBitmapInfo(rawValue: alphaInfo.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)
        } else {
            bitmapInfo = CGBitmapInfo(rawValue: alphaInfo.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        }

        let bytesPerRow = 0 // Let CoreGraphics compute aligned stride.
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: targetBitsPerComponent,
            bytesPerRow: bytesPerRow,
            space: displayP3,
            bitmapInfo: bitmapInfo.rawValue
        ) else {
            return nil
        }

        context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    private static func addingTIFFCompression(_ compression: Int, to properties: [CFString: Any]) -> [CFString: Any] {
        var updated = properties
        var tiff = (updated[kCGImagePropertyTIFFDictionary] as? [CFString: Any]) ?? [:]
        tiff[kCGImagePropertyTIFFCompression] = compression
        updated[kCGImagePropertyTIFFDictionary] = tiff
        return updated
    }

    private static func merging(_ base: [CFString: Any], extra: [CFString: Any]) -> [CFString: Any] {
        var merged = base
        for (key, value) in extra {
            merged[key] = value
        }
        return merged
    }

    private static func replacingExtension(of url: URL, with ext: String) -> URL {
        let currentExt = url.pathExtension.lowercased()
        if currentExt == ext.lowercased() {
            return url
        }
        return url.deletingPathExtension().appendingPathExtension(ext)
    }

    private struct SharedFormatters: @unchecked Sendable {
        let exifDateTime: DateFormatter
        let utcDateStamp: DateFormatter
        let utcTimeStamp: DateFormatter

        static func makeDefault() -> SharedFormatters {
            let exif = DateFormatter()
            exif.locale = Locale(identifier: "en_US_POSIX")
            exif.timeZone = TimeZone.current
            exif.dateFormat = "yyyy:MM:dd HH:mm:ss"

            let gpsDate = DateFormatter()
            gpsDate.locale = Locale(identifier: "en_US_POSIX")
            gpsDate.timeZone = TimeZone(secondsFromGMT: 0)
            gpsDate.dateFormat = "yyyy:MM:dd"

            let gpsTime = DateFormatter()
            gpsTime.locale = Locale(identifier: "en_US_POSIX")
            gpsTime.timeZone = TimeZone(secondsFromGMT: 0)
            gpsTime.dateFormat = "HH:mm:ss"

            return SharedFormatters(
                exifDateTime: exif,
                utcDateStamp: gpsDate,
                utcTimeStamp: gpsTime
            )
        }
    }

    private static let formatterLock = OSAllocatedUnfairLock(initialState: SharedFormatters.makeDefault())

    private static func formatEXIFDateTime(_ date: Date) -> String {
        formatterLock.withLock { state in
            state.exifDateTime.timeZone = TimeZone.current
            return state.exifDateTime.string(from: date)
        }
    }

    private static func formatSubseconds(_ date: Date) -> String {
        let frac = date.timeIntervalSince1970 - floor(date.timeIntervalSince1970)
        let millis = min(max(Int((frac * 1000.0).rounded()), 0), 999)
        return String(format: "%03d", millis)
    }

    private static func formatTimezoneOffset(for date: Date) -> String {
        let totalSeconds = TimeZone.current.secondsFromGMT(for: date)
        let sign = totalSeconds >= 0 ? "+" : "-"
        let absSeconds = abs(totalSeconds)
        let hours = absSeconds / 3_600
        let minutes = (absSeconds % 3_600) / 60
        return String(format: "%@%02d:%02d", sign, hours, minutes)
    }

    private static func formatUTCDateStamp(_ date: Date) -> String {
        formatterLock.withLock { $0.utcDateStamp.string(from: date) }
    }

    private static func formatUTCTimeStamp(_ date: Date) -> String {
        formatterLock.withLock { $0.utcTimeStamp.string(from: date) }
    }
}
