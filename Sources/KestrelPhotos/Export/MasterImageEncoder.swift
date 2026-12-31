import CoreGraphics
import Foundation
import ImageIO
import KestrelCore
import UniformTypeIdentifiers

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
/// Uses Apple `ImageIO` (`CGImageDestination`) in Display P3 color space and supports:
/// - `.heif10Bit`: `UTType.heic` with Display P3 color space and clean 8-bit HEIC / JPEG fallback.
/// - `.tiff16Bit`: `UTType.tiff` with lossless LZW compression.
/// - `.jpegFull`: `UTType.jpeg` at `0.96` compression quality.
public enum MasterImageEncoder {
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
    ///   If the primary HEIC destination rejects the input buffer (for example, when a 10-bit destination
    ///   receives an 8-bit image on certain hardware/OS configurations), this encoder retries with an
    ///   8-bit Display P3 HEIC and finally a full-quality JPEG, adjusting the returned file URL extension
    ///   so the container and filename always match.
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
        let exceeds16BitDimensionLimit = max(item.cgImage.width, item.cgImage.height) > 65_535

        switch format {
        case .heif10Bit:
            if !exceeds16BitDimensionLimit {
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
            }

            // Fallback 3: Lossless 16-bit LZW TIFF (handles ultra-wide >65,535 px full-sensor panoramas).
            let tiffFallbackURL = replacingExtension(of: destinationURL, with: "tiff")
            let wroteTIFF: Bool = autoreleasepool {
                let tiffFallbackProps = addingTIFFCompression(tiffCompressionLZW, to: merging(baseMetadata, extra: [
                    kCGImagePropertyPixelWidth: item.cgImage.width,
                    kCGImagePropertyPixelHeight: item.cgImage.height
                ]))
                return writeImage(item.cgImage, to: tiffFallbackURL, utType: .tiff, properties: tiffFallbackProps)
            }
            if wroteTIFF {
                return EncodedMasterResult(url: tiffFallbackURL, utType: .tiff, didFallbackFormat: true)
            }

            throw LibraryExportError.encodingFailed(
                title: item.title,
                format: format,
                reason: "HEIC (10-bit and 8-bit), JPEG, and TIFF ImageIO destinations all failed to finalize."
            )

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
            if !exceeds16BitDimensionLimit {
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
            let wroteTIFF: Bool = autoreleasepool {
                let tiffFallbackProps = addingTIFFCompression(tiffCompressionLZW, to: merging(baseMetadata, extra: [
                    kCGImagePropertyPixelWidth: item.cgImage.width,
                    kCGImagePropertyPixelHeight: item.cgImage.height
                ]))
                return writeImage(item.cgImage, to: tiffFallbackURL, utType: .tiff, properties: tiffFallbackProps)
            }
            if wroteTIFF {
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
                tiff[kCGImagePropertyTIFFDateTime] = exifDate
                exif[kCGImagePropertyExifDateTimeOriginal] = exifDate
                exif[kCGImagePropertyExifSubsecTimeOriginal] = subsec
            }
            if let focalLength = meta.focalLengthMM, focalLength.isFinite, focalLength > 0 {
                exif[kCGImagePropertyExifFocalLength] = focalLength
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
                    gps[kCGImagePropertyGPSDateStamp] = formatUTCDate(gpsDate, pattern: "yyyy:MM:dd")
                    gps[kCGImagePropertyGPSTimeStamp] = formatUTCDate(gpsDate, pattern: "HH:mm:ss")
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

    private static func writeImage(
        _ cgImage: CGImage,
        to url: URL,
        utType: UTType,
        properties: [CFString: Any]
    ) -> Bool {
        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL,
            utType.identifier as CFString,
            1,
            nil
        ) else {
            return false
        }
        CGImageDestinationAddImage(destination, cgImage, properties as CFDictionary)
        let ok = CGImageDestinationFinalize(destination)
        if !ok {
            try? FileManager.default.removeItem(at: url)
        }
        return ok
    }

    private static func prepareDisplayP3Image(
        from source: CGImage,
        targetBitsPerComponent: Int,
        allowAlpha: Bool
    ) -> CGImage? {
        guard let displayP3 = CGColorSpace(name: CGColorSpace.displayP3) else {
            return nil
        }

        // Preserve source directly when color space, bit depth, and alpha contract already match.
        if source.colorSpace?.name == CGColorSpace.displayP3,
           source.bitsPerComponent == targetBitsPerComponent {
            let hasAlpha = source.alphaInfo != .none && source.alphaInfo != .noneSkipFirst && source.alphaInfo != .noneSkipLast
            if allowAlpha || !hasAlpha {
                return source
            }
        }

        let width = source.width
        let height = source.height
        guard width > 0, height > 0 else { return nil }

        let alphaInfo: CGImageAlphaInfo = allowAlpha ? .premultipliedLast : .noneSkipLast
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

    private static func formatEXIFDateTime(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return formatter.string(from: date)
    }

    private static func formatSubseconds(_ date: Date) -> String {
        let frac = date.timeIntervalSince1970 - floor(date.timeIntervalSince1970)
        let millis = min(max(Int((frac * 1000.0).rounded()), 0), 999)
        return String(format: "%03d", millis)
    }

    private static func formatUTCDate(_ date: Date, pattern: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = pattern
        return formatter.string(from: date)
    }
}
