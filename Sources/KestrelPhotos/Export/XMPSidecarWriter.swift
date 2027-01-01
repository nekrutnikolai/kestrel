import Foundation
import KestrelCore

/// Non-destructive Adobe XMP sidecar writer for exported RAW and photo copies (ADR-006).
///
/// Writes species identifications, keywords, and descriptions into `<filename>.xmp` sidecar
/// files alongside **copied** or **exported** assets so original camera RAW bytes remain untouched.
public enum XMPSidecarWriter {
    /// Writes an XMP sidecar file next to an exported asset copy.
    ///
    /// Args:
    ///   sidecarURL: Destination `.xmp` file URL.
    ///   keywords: Keywords to embed under `dc:subject` (deduplicated while preserving order).
    ///   caption: Optional human-readable description stored in `dc:description`.
    ///   title: Optional title stored in `dc:title`.
    ///   creatorTool: Application identifier recorded in `xmp:CreatorTool`.
    ///
    /// Throws:
    ///   An error if the sidecar XML cannot be written to disk.
    public static func write(
        to sidecarURL: URL,
        keywords: [String],
        caption: String? = nil,
        title: String? = nil,
        creatorTool: String = "Kestrel"
    ) throws {
        let xml = makeXMPString(
            keywords: keywords,
            caption: caption,
            title: title,
            creatorTool: creatorTool
        )
        guard let data = xml.data(using: .utf8) else {
            return
        }
        try data.write(to: sidecarURL, options: .atomic)
    }

    /// Derives normalized IPTC/XMP keywords from an asset's optional species label and extra tags.
    ///
    /// If `speciesLabel` contains a parenthetical scientific name such as
    /// `"American Kestrel (Falco sparverius)"`, both the common name, scientific name,
    /// and a `species:` tag are included alongside the original label.
    ///
    /// Args:
    ///   speciesLabel: Optional wildlife identification string from `PhotoAsset.speciesLabel`.
    ///   additionalKeywords: Caller-supplied keywords (e.g., `"Kestrel Focus Stack"`).
    ///
    /// Returns:
    ///   Order-preserving, deduplicated list of non-empty keywords.
    public static func normalizedKeywords(
        speciesLabel: String?,
        additionalKeywords: [String] = []
    ) -> [String] {
        var result: [String] = []
        var seen = Set<String>()

        func appendUnique(_ raw: String) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            let key = trimmed.lowercased()
            if seen.insert(key).inserted {
                result.append(trimmed)
            }
        }

        for keyword in additionalKeywords {
            appendUnique(keyword)
        }

        if let speciesLabel {
            let trimmed = speciesLabel.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                if let openIdx = trimmed.firstIndex(of: "("),
                   let closeIdx = trimmed.lastIndex(of: ")"),
                   openIdx < closeIdx {
                    let common = trimmed[..<openIdx].trimmingCharacters(in: .whitespacesAndNewlines)
                    let scientific = trimmed[trimmed.index(after: openIdx)..<closeIdx]
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !common.isEmpty {
                        appendUnique(common)
                    }
                    if !scientific.isEmpty {
                        appendUnique(scientific)
                        appendUnique("species:\(scientific)")
                    }
                } else {
                    appendUnique(trimmed)
                }
            }
        }

        return result
    }

    /// Generates an XMP packet string containing Dublin Core and CreatorTool metadata.
    ///
    /// Args:
    ///   keywords: Keywords to serialize inside `dc:subject`.
    ///   caption: Optional description serialized inside `dc:description`.
    ///   title: Optional title serialized inside `dc:title`.
    ///   creatorTool: Application name written to `xmp:CreatorTool`.
    ///
    /// Returns:
    ///   UTF-8 compatible XMP XML packet string.
    public static func makeXMPString(
        keywords: [String],
        caption: String? = nil,
        title: String? = nil,
        creatorTool: String = "Kestrel"
    ) -> String {
        let uniqueKeywords = normalizedKeywords(speciesLabel: nil, additionalKeywords: keywords)
            .map(stripIllegalXMLCharacters)
            .filter { !$0.isEmpty }
        var lines: [String] = [
            "<?xpacket begin=\"\u{FEFF}\" id=\"W5M0MpCehiHzreSzNTczkc9d\"?>",
            "<x:xmpmeta xmlns:x=\"adobe:ns:meta/\">",
            "  <rdf:RDF xmlns:rdf=\"http://www.w3.org/1999/02/22-rdf-syntax-ns#\">",
            "    <rdf:Description rdf:about=\"\"",
            "      xmlns:dc=\"http://purl.org/dc/elements/1.1/\"",
            "      xmlns:xmp=\"http://ns.adobe.com/xap/1.0/\"",
            "      xmp:CreatorTool=\"\(escapeXML(creatorTool))\">"
        ]

        if let rawTitle = title {
            let cleanTitle = stripIllegalXMLCharacters(rawTitle).trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanTitle.isEmpty {
                lines.append("      <dc:title>")
                lines.append("        <rdf:Alt>")
                lines.append("          <rdf:li xml:lang=\"x-default\">\(escapeXML(cleanTitle))</rdf:li>")
                lines.append("        </rdf:Alt>")
                lines.append("      </dc:title>")
            }
        }

        if let rawCaption = caption {
            let cleanCaption = stripIllegalXMLCharacters(rawCaption).trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanCaption.isEmpty {
                lines.append("      <dc:description>")
                lines.append("        <rdf:Alt>")
                lines.append("          <rdf:li xml:lang=\"x-default\">\(escapeXML(cleanCaption))</rdf:li>")
                lines.append("        </rdf:Alt>")
                lines.append("      </dc:description>")
            }
        }

        if !uniqueKeywords.isEmpty {
            lines.append("      <dc:subject>")
            lines.append("        <rdf:Bag>")
            for kw in uniqueKeywords {
                lines.append("          <rdf:li>\(escapeXML(kw))</rdf:li>")
            }
            lines.append("        </rdf:Bag>")
            lines.append("      </dc:subject>")
        }

        lines.append("    </rdf:Description>")
        lines.append("  </rdf:RDF>")
        lines.append("</x:xmpmeta>")
        lines.append("<?xpacket end=\"w\"?>")
        return lines.joined(separator: "\n") + "\n"
    }

    /// Strips control characters illegal in XML 1.0 (preserving `\t`, `\n`, `\r`).
    private static func stripIllegalXMLCharacters(_ value: String) -> String {
        var filtered = String.UnicodeScalarView()
        filtered.reserveCapacity(value.unicodeScalars.count)
        for scalar in value.unicodeScalars {
            let v = scalar.value
            if v == 0x09 || v == 0x0A || v == 0x0D {
                filtered.append(scalar)
            } else if v <= 0x1F || v == 0xFFFE || v == 0xFFFF {
                continue
            } else {
                filtered.append(scalar)
            }
        }
        return String(filtered)
    }

    private static func escapeXML(_ value: String) -> String {
        var escaped = stripIllegalXMLCharacters(value)
        escaped = escaped.replacingOccurrences(of: "&", with: "&amp;")
        escaped = escaped.replacingOccurrences(of: "<", with: "&lt;")
        escaped = escaped.replacingOccurrences(of: ">", with: "&gt;")
        escaped = escaped.replacingOccurrences(of: "\"", with: "&quot;")
        escaped = escaped.replacingOccurrences(of: "'", with: "&apos;")
        return escaped
    }
}
