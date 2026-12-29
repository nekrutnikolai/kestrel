import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Fast Tier-1 EXIF/TIFF/GPS metadata reader backed by ImageIO (`CGImageSource`).
/// Reads headers without decoding full pixel buffers.
public enum EXIFExtractor {
    public static let supportedRAWExtensions: Set<String> = [
        "arw", "cr2", "cr3", "nef", "nrw", "raf", "orf", "rw2", "dng", "pef", "srw", "iiq", "3fr"
    ]

    public static let supportedStandardExtensions: Set<String> = [
        "heic", "heif", "jpg", "jpeg", "png", "tif", "tiff"
    ]

    /// Checks whether a file URL has a supported RAW or standard photographic extension.
    ///
    /// Args:
    ///   url: Local file URL to inspect.
    ///
    /// Returns:
    ///   `true` if Kestrel can index and decode the file; otherwise `false`.
    public static func isSupportedImageURL(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if supportedRAWExtensions.contains(ext) || supportedStandardExtensions.contains(ext) {
            return true
        }
        if let utType = UTType(filenameExtension: ext) {
            return utType.conforms(to: .rawImage) || utType.conforms(to: .image)
        }
        return false
    }

    /// Checks whether a file URL points to a camera RAW image format.
    ///
    /// Args:
    ///   url: Local file URL to inspect.
    ///
    /// Returns:
    ///   `true` if the extension or `UTType` conforms to a camera RAW format.
    public static func isRAWURL(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if supportedRAWExtensions.contains(ext) { return true }
        if let utType = UTType(filenameExtension: ext) {
            return utType.conforms(to: .rawImage)
        }
        return false
    }

    /// Extracts EXIF, TIFF, optics, and GPS metadata from an image URL without demosaicing.
    ///
    /// Args:
    ///   url: Local file URL of a RAW or standard image file.
    ///
    /// Returns:
    ///   Populated `EXIFMetadata`, falling back to filesystem timestamps if EXIF dates are absent.
    public static func extract(from url: URL) -> EXIFMetadata {
        var meta = EXIFMetadata(isRAW: isRAWURL(url))
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            if let values = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey]) {
                meta.captureDate = values.creationDate ?? values.contentModificationDate
            }
            return meta
        }

        meta.pixelWidth = props[kCGImagePropertyPixelWidth] as? Int
        meta.pixelHeight = props[kCGImagePropertyPixelHeight] as? Int

        if let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            meta.cameraMake = (tiff[kCGImagePropertyTIFFMake] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            meta.cameraModel = (tiff[kCGImagePropertyTIFFModel] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            meta.lensModel = (exif[kCGImagePropertyExifLensModel] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            meta.focalLengthMM = exif[kCGImagePropertyExifFocalLength] as? Double
            meta.apertureFNumber = exif[kCGImagePropertyExifFNumber] as? Double
            meta.shutterSpeedSeconds = exif[kCGImagePropertyExifExposureTime] as? Double
            if let isos = exif[kCGImagePropertyExifISOSpeedRatings] as? [Int], let first = isos.first {
                meta.iso = first
            }
            if let dateStr = exif[kCGImagePropertyExifDateTimeOriginal] as? String {
                let subsec = exif[kCGImagePropertyExifSubsecTimeOriginal] as? String
                meta.captureDate = parseEXIFDate(dateStr, subsec: subsec)
            }
        }

        if let gps = props[kCGImagePropertyGPSDictionary] as? [CFString: Any] {
            if var lat = gps[kCGImagePropertyGPSLatitude] as? Double {
                if (gps[kCGImagePropertyGPSLatitudeRef] as? String)?.uppercased() == "S" { lat = -lat }
                meta.latitude = lat
            }
            if var lon = gps[kCGImagePropertyGPSLongitude] as? Double {
                if (gps[kCGImagePropertyGPSLongitudeRef] as? String)?.uppercased() == "W" { lon = -lon }
                meta.longitude = lon
            }
        }

        if meta.captureDate == nil,
           let values = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey]) {
            meta.captureDate = values.creationDate ?? values.contentModificationDate
        }

        return meta
    }

    private static func parseEXIFDate(_ string: String, subsec: String?) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        guard let base = formatter.date(from: string) else { return nil }
        if let subsec, !subsec.isEmpty, let frac = Double("0." + subsec) {
            return base.addingTimeInterval(frac)
        }
        return base
    }
}
