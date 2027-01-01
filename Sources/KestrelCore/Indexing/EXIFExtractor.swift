import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Fast Tier 1 EXIF, TIFF, optics, orientation, and GPS metadata reader backed by ImageIO (`CGImageSource`).
///
/// Reads container headers without demosaicing full RAW pixel buffers.
public enum EXIFExtractor {
    /// Disables ImageIO's global decoded-bitmap cache during header-only EXIF inspection.
    private static var uncachedSourceOptions: CFDictionary {
        [kCGImageSourceShouldCache: false] as CFDictionary
    }

    /// Known lowercase camera RAW filename extensions supported directly or via UTType conformance.
    public static let supportedRAWExtensions: Set<String> = [
        "arw", "cr2", "cr3", "crw", "nef", "nrw", "raf", "orf", "rw2",
        "dng", "pef", "srw", "sr2", "iiq", "3fr", "gpr", "mos", "erf"
    ]

    /// Known lowercase standard image filename extensions supported by Kestrel.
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

    /// Checks whether a Uniform Type Identifier string represents a camera RAW image.
    ///
    /// Args:
    ///   utiString: Uniform Type Identifier string (e.g., `"com.sony.arw-raw-image"`).
    ///   filename: Optional filename whose extension is checked as a fallback.
    ///
    /// Returns:
    ///   `true` if the UTI or filename extension indicates a camera RAW file.
    public static func isRAWIdentifier(utiString: String?, filename: String? = nil) -> Bool {
        if let utiString, let utType = UTType(utiString), utType.conforms(to: .rawImage) {
            return true
        }
        if let filename {
            let ext = (filename as NSString).pathExtension.lowercased()
            if supportedRAWExtensions.contains(ext) { return true }
            if let utType = UTType(filenameExtension: ext), utType.conforms(to: .rawImage) {
                return true
            }
        }
        return false
    }

    /// Extracts EXIF, TIFF, optics, orientation, and GPS metadata from a local file URL without demosaicing.
    ///
    /// Args:
    ///   url: Local file URL of a RAW or standard image file.
    ///
    /// Returns:
    ///   Populated `EXIFMetadata`, falling back to filesystem timestamps if EXIF dates are absent.
    public static func extract(from url: URL) -> EXIFMetadata {
        let fallbackDate = (try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey]))
            .flatMap { $0.creationDate ?? $0.contentModificationDate }
        let urlIsRAW = isRAWURL(url)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, Self.uncachedSourceOptions) else {
            return EXIFMetadata(captureDate: fallbackDate, isRAW: urlIsRAW)
        }
        return extract(from: source, isRAWHint: urlIsRAW, fallbackDate: fallbackDate)
    }

    /// Extracts EXIF, TIFF, optics, orientation, and GPS metadata from in-memory image bytes.
    ///
    /// Args:
    ///   data: Encoded RAW or standard image bytes.
    ///   isRAWHint: Initial RAW hint from caller or `PhotoKit` resource metadata.
    ///   fallbackDate: Fallback capture timestamp if EXIF `DateTimeOriginal` is absent.
    ///   fallbackSize: Fallback pixel width and height if missing from container headers.
    ///   fallbackLocation: Fallback WGS-84 coordinates if missing from EXIF GPS headers.
    ///
    /// Returns:
    ///   Populated `EXIFMetadata` combining container headers with any needed fallbacks.
    public static func extract(
        from data: Data,
        isRAWHint: Bool = false,
        fallbackDate: Date? = nil,
        fallbackSize: (width: Int, height: Int)? = nil,
        fallbackLocation: (latitude: Double, longitude: Double)? = nil
    ) -> EXIFMetadata {
        guard let source = CGImageSourceCreateWithData(data as CFData, Self.uncachedSourceOptions) else {
            return EXIFMetadata(
                captureDate: fallbackDate,
                pixelWidth: fallbackSize?.width,
                pixelHeight: fallbackSize?.height,
                latitude: fallbackLocation?.latitude,
                longitude: fallbackLocation?.longitude,
                isRAW: isRAWHint
            )
        }
        return extract(
            from: source,
            isRAWHint: isRAWHint,
            fallbackDate: fallbackDate,
            fallbackSize: fallbackSize,
            fallbackLocation: fallbackLocation
        )
    }

    /// Extracts metadata from an already-created `CGImageSource`.
    ///
    /// Args:
    ///   source: Open ImageIO `CGImageSource`.
    ///   isRAWHint: Initial RAW hint based on extension or `PHAssetResource`.
    ///   fallbackDate: Optional fallback timestamp.
    ///   fallbackSize: Optional fallback `(width, height)` in pixels.
    ///   fallbackLocation: Optional fallback `(latitude, longitude)`.
    ///
    /// Returns:
    ///   Orientation-aware `EXIFMetadata` including subsecond timestamps, timezone offsets, and GPS fix time.
    public static func extract(
        from source: CGImageSource,
        isRAWHint: Bool = false,
        fallbackDate: Date? = nil,
        fallbackSize: (width: Int, height: Int)? = nil,
        fallbackLocation: (latitude: Double, longitude: Double)? = nil
    ) -> EXIFMetadata {
        let sourceUTI = CGImageSourceGetType(source) as String?
        var meta = EXIFMetadata(
            captureDate: fallbackDate,
            pixelWidth: fallbackSize?.width,
            pixelHeight: fallbackSize?.height,
            latitude: fallbackLocation?.latitude,
            longitude: fallbackLocation?.longitude,
            isRAW: isRAWHint || isRAWIdentifier(utiString: sourceUTI)
        )

        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, Self.uncachedSourceOptions) as? [CFString: Any] else {
            return meta
        }

        let rawW = (props[kCGImagePropertyPixelWidth] as? Int) ?? meta.pixelWidth
        let rawH = (props[kCGImagePropertyPixelHeight] as? Int) ?? meta.pixelHeight
        let topOrientation = props[kCGImagePropertyOrientation] as? Int
        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        let orientation = topOrientation ?? (tiff?[kCGImagePropertyTIFFOrientation] as? Int) ?? 1

        if let rawW, let rawH {
            if (5...8).contains(orientation) {
                meta.pixelWidth = rawH
                meta.pixelHeight = rawW
            } else {
                meta.pixelWidth = rawW
                meta.pixelHeight = rawH
            }
        }

        if let tiff {
            meta.cameraMake = (tiff[kCGImagePropertyTIFFMake] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            meta.cameraModel = (tiff[kCGImagePropertyTIFFModel] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            meta.lensModel = (exif[kCGImagePropertyExifLensModel] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            meta.focalLengthMM = exif[kCGImagePropertyExifFocalLength] as? Double
            if let eqDouble = exif[kCGImagePropertyExifFocalLenIn35mmFilm] as? Double, eqDouble > 0 {
                meta.focalLength35mmEquivalent = eqDouble
            } else if let eqInt = exif[kCGImagePropertyExifFocalLenIn35mmFilm] as? Int, eqInt > 0 {
                meta.focalLength35mmEquivalent = Double(eqInt)
            }
            meta.apertureFNumber = exif[kCGImagePropertyExifFNumber] as? Double
            meta.shutterSpeedSeconds = exif[kCGImagePropertyExifExposureTime] as? Double
            if let isos = exif[kCGImagePropertyExifISOSpeedRatings] as? [Int], let first = isos.first {
                meta.iso = first
            }
            if let dateStr = exif[kCGImagePropertyExifDateTimeOriginal] as? String {
                let subsec = exif[kCGImagePropertyExifSubsecTimeOriginal] as? String
                let offset = exif[kCGImagePropertyExifOffsetTimeOriginal] as? String
                if let parsed = parseEXIFDate(dateStr, subsec: subsec, offsetString: offset) {
                    meta.captureDate = parsed
                }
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
            if let gpsDate = gps[kCGImagePropertyGPSDateStamp] as? String,
               let gpsTime = gps[kCGImagePropertyGPSTimeStamp] as? String {
                meta.gpsTimestamp = parseEXIFDate("\(gpsDate) \(gpsTime)", subsec: nil, offsetString: "+00:00")
            }
        }

        return meta
    }

    /// Parses an EXIF `"YYYY:MM:DD HH:MM:SS"` timestamp with optional space-padded subseconds and timezone offset.
    ///
    /// Uses pure calendar arithmetic rather than allocating a `DateFormatter`, avoiding local DST gap failures.
    ///
    /// Args:
    ///   string: Base EXIF date-time string (`"YYYY:MM:DD HH:MM:SS"`).
    ///   subsec: Optional `SubSecTimeOriginal` string (trailing spaces or non-digits are stripped).
    ///   offsetString: Optional `OffsetTimeOriginal` ISO offset (`"+02:00"`, `"-07:00"`, or `"Z"`).
    ///
    /// Returns:
    ///   Parsed `Date`, or `nil` if `string` is malformed.
    public static func parseEXIFDate(_ string: String, subsec: String?, offsetString: String?) -> Date? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(whereSeparator: { $0 == ":" || $0 == "-" || $0 == " " || $0 == "T" })
        guard parts.count >= 6,
              let year = Int(parts[0]),
              let month = Int(parts[1]),
              let day = Int(parts[2]),
              let hour = Int(parts[3]),
              let minute = Int(parts[4]) else {
            return nil
        }

        let rawSecondToken = parts[5]
        let hasTrailingZ = rawSecondToken.hasSuffix("Z") || rawSecondToken.hasSuffix("z")
        let cleanSecondToken = hasTrailingZ ? rawSecondToken.dropLast() : rawSecondToken
        let secFields = cleanSecondToken.split(separator: ".")
        guard let second = Int(secFields[0]) else { return nil }

        let timeZone = parseTimeZoneOffset(offsetString) ?? (hasTrailingZ ? TimeZone(secondsFromGMT: 0) : nil) ?? TimeZone.current
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone

        var comps = DateComponents()
        comps.year = year
        comps.month = month
        comps.day = day
        comps.hour = hour
        comps.minute = minute
        comps.second = second
        comps.timeZone = timeZone

        guard let base = calendar.date(from: comps) else { return nil }

        var fractionalSeconds: Double = 0
        if secFields.count > 1 {
            let digits = secFields[1].prefix(while: \.isNumber)
            if !digits.isEmpty, let frac = Double("0." + digits) {
                fractionalSeconds = frac
            }
        } else if let subsec {
            let digits = subsec.trimmingCharacters(in: .whitespacesAndNewlines).prefix(while: \.isNumber)
            if !digits.isEmpty, let frac = Double("0." + digits) {
                fractionalSeconds = frac
            }
        }

        return fractionalSeconds > 0 ? base.addingTimeInterval(fractionalSeconds) : base
    }

    private static func parseTimeZoneOffset(_ raw: String?) -> TimeZone? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        if raw.uppercased() == "Z" {
            return TimeZone(secondsFromGMT: 0)
        }
        let sign: Int
        var body = raw[...]
        if body.first == "+" {
            sign = 1
            body = body.dropFirst()
        } else if body.first == "-" {
            sign = -1
            body = body.dropFirst()
        } else {
            return nil
        }

        let pieces = body.split(separator: ":")
        guard let hours = pieces.first.flatMap({ Int($0) }) else { return nil }
        let minutes = pieces.count > 1 ? (Int(pieces[1]) ?? 0) : 0
        guard (0...14).contains(hours), (0...59).contains(minutes) else { return nil }
        return TimeZone(secondsFromGMT: sign * (hours * 3_600 + minutes * 60))
    }
}
