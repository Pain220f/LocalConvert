import CoreGraphics
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Unified, read-only metadata reader for the dedicated Metadata workspace.
///
/// Covers Images (ImageIO + XMP), PDFs (Info dictionary + catalog XMP + embedded JPEG check),
/// Word (`.docx`, `.doc`), Documents (`.odt`, `.rtf`, `.rtfd`, `.pages`, `.txt`, `.md`),
/// and macOS filesystem/extended attributes (`kMDItemWhereFroms`, `com.apple.quarantine`).
enum MetadataReaderService {
    /// Allowed content types for the Metadata section's open panel.
    static var supportedOpenTypes: [UTType] {
        var types: [UTType] = [
            .image, .pdf,
            OfficeMetadataReader.docxType,
            OfficeMetadataReader.docType,
            OfficeMetadataReader.odtType,
            OfficeMetadataReader.pagesType,
            .rtf, .rtfd, .plainText,
        ]
        if let docm = OfficeMetadataReader.docmType { types.append(docm) }
        if let dotx = OfficeMetadataReader.dotxType { types.append(dotx) }
        if let md = OfficeMetadataReader.markdownType { types.append(md) }
        return types
    }

    static func supports(_ url: URL) -> Bool {
        let type = (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType
        if let type, type.conforms(to: .image) || type.conforms(to: .pdf) { return true }
        if let type, OfficeMetadataReader.isDocumentType(type, url: url) { return true }
        return OfficeMetadataReader.isDocumentType(.data, url: url)
    }

    /// Reads all available metadata off the main actor.
    static func read(from url: URL) async -> MetadataReport {
        await Task.detached(priority: .userInitiated) {
            readSync(from: url)
        }.value
    }

    private static func readSync(from url: URL) -> MetadataReport {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        let keys: Set<URLResourceKey> = [
            .contentTypeKey, .creationDateKey, .contentModificationDateKey,
            .isDirectoryKey, .isPackageKey,
        ]
        let values = try? url.resourceValues(forKeys: keys)
        let type = values?.contentType
        let byteCount = (try? FileStorageService.byteCount(at: url)) ?? 0

        var entries: [MetadataEntry] = []
        var warnings: [String] = []

        // 1. Common filesystem & macOS extended attributes
        entries.append(contentsOf: readFilesystemMetadata(url: url, values: values, byteCount: byteCount))
        entries.append(contentsOf: readExtendedAttributes(url: url))

        // 2. Format-specific metadata
        let kindLabel: String
        if let type, type.conforms(to: .pdf) {
            kindLabel = "PDF Document"
            let pdf = readPDFMetadata(url: url)
            entries.append(contentsOf: pdf.entries)
            warnings.append(contentsOf: pdf.warnings)
        } else if let type, type.conforms(to: .image) {
            kindLabel = type.localizedDescription ?? "Image"
            let img = readImageMetadata(url: url)
            entries.append(contentsOf: img.entries)
            warnings.append(contentsOf: img.warnings)
        } else if OfficeMetadataReader.isDocumentType(type ?? .data, url: url) {
            kindLabel = OfficeMetadataReader.kindLabel(for: type, url: url)
            let doc = OfficeMetadataReader.read(url: url, type: type, byteCount: byteCount)
            entries.append(contentsOf: doc.entries)
            warnings.append(contentsOf: doc.warnings)
        } else {
            kindLabel = type?.localizedDescription ?? "Unsupported File"
            warnings.append("This file type is not in V1 scope (Images, PDF, Word, Documents). Showing filesystem metadata only.")
        }

        // Deduplicate entries that have identical id (keep first occurrence).
        var seen = Set<String>()
        let unique = entries.filter { seen.insert($0.id).inserted }

        return MetadataReport(
            url: url,
            fileName: url.lastPathComponent,
            contentType: type,
            kindLabel: kindLabel,
            byteCount: byteCount,
            entries: unique,
            warnings: warnings
        )
    }

    // MARK: - Filesystem & macOS Extended Attributes

    private static func readFilesystemMetadata(url: URL, values: URLResourceValues?, byteCount: Int64) -> [MetadataEntry] {
        var result: [MetadataEntry] = [
            MetadataEntry(category: .technical, key: "File Name", rawKey: "File · Name", value: url.lastPathComponent),
            MetadataEntry(category: .technical, key: "Exact Size", rawKey: "File · Size",
                          value: "\(ByteCount.format(byteCount)) (\(ByteCount.exact(byteCount)))"),
        ]
        if let type = values?.contentType {
            result.append(MetadataEntry(
                category: .technical,
                key: "Content Type (UTI)",
                rawKey: "File · UTType",
                value: "\(type.localizedDescription ?? type.identifier) (\(type.identifier))"
            ))
        }
        if let created = values?.creationDate {
            result.append(MetadataEntry(
                category: .technical,
                key: "File Created",
                rawKey: "File · CreationDate",
                value: created.formatted(date: .abbreviated, time: .standard)
            ))
        }
        if let modified = values?.contentModificationDate {
            result.append(MetadataEntry(
                category: .technical,
                key: "File Modified",
                rawKey: "File · ModificationDate",
                value: modified.formatted(date: .abbreviated, time: .standard)
            ))
        }
        return result
    }

    private static func readExtendedAttributes(url: URL) -> [MetadataEntry] {
        var result: [MetadataEntry] = []

        // Download source URLs attached by Safari/Chrome/Mail/AirDrop.
        if let data = readXattr(name: "com.apple.metadata:kMDItemWhereFroms", at: url),
           let urls = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String] {
            let nonEmpty = urls.filter { !$0.isEmpty }
            if !nonEmpty.isEmpty {
                result.append(MetadataEntry(
                    category: .privacy,
                    key: "Downloaded From (WhereFroms)",
                    rawKey: "xattr · com.apple.metadata:kMDItemWhereFroms",
                    value: nonEmpty.joined(separator: "\n"),
                    isPrivacySensitive: true
                ))
            }
        }

        // macOS Gatekeeper quarantine flag (format: flags;timestamp_hex;agent;uuid).
        if let data = readXattr(name: "com.apple.quarantine", at: url),
           let raw = String(data: data, encoding: .utf8) {
            let parts = raw.split(separator: ";", omittingEmptySubsequences: false)
            if parts.count >= 3, !parts[2].isEmpty {
                let agent = String(parts[2])
                var detail = agent
                if let epoch = UInt64(parts[1], radix: 16) {
                    let date = Date(timeIntervalSince1970: TimeInterval(epoch))
                    detail += " · \(date.formatted(date: .abbreviated, time: .shortened))"
                }
                result.append(MetadataEntry(
                    category: .privacy,
                    key: "Download Quarantine Agent",
                    rawKey: "xattr · com.apple.quarantine",
                    value: detail,
                    isPrivacySensitive: true
                ))
            }
        }

        return result
    }

    private static func readXattr(name: String, at url: URL) -> Data? {
        let size = getxattr(url.path, name, nil, 0, 0, 0)
        guard size > 0, size <= 65_536 else { return nil }
        var data = Data(count: size)
        let read = data.withUnsafeMutableBytes { buffer -> Int in
            guard let base = buffer.baseAddress else { return -1 }
            return getxattr(url.path, name, base, size, 0, 0)
        }
        guard read > 0 else { return nil }
        data.count = read
        return data
    }

    // MARK: - Image Metadata (ImageIO + XMP)

    private static func readImageMetadata(url: URL) -> (entries: [MetadataEntry], warnings: [String]) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return ([], ["ImageIO could not open this image."])
        }
        let frameCount = CGImageSourceGetCount(source)
        guard frameCount > 0 else {
            return ([], ["Image contains no readable frames."])
        }

        var entries: [MetadataEntry] = [
            MetadataEntry(category: .technical, key: "Frames", rawKey: "Image · Frames", value: String(frameCount)),
        ]
        var warnings: [String] = []

        if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any] {
            if let width = props[kCGImagePropertyPixelWidth as String] as? NSNumber,
               let height = props[kCGImagePropertyPixelHeight as String] as? NSNumber {
                entries.append(MetadataEntry(
                    category: .technical,
                    key: "Dimensions",
                    rawKey: "PixelWidth × PixelHeight",
                    value: "\(width.intValue) × \(height.intValue) px"
                ))
            }
            if let dpiX = props[kCGImagePropertyDPIWidth as String] as? NSNumber,
               let dpiY = props[kCGImagePropertyDPIHeight as String] as? NSNumber {
                entries.append(MetadataEntry(
                    category: .technical,
                    key: "Resolution (DPI)",
                    rawKey: "DPIWidth × DPIHeight",
                    value: "\(Int(dpiX.doubleValue.rounded())) × \(Int(dpiY.doubleValue.rounded())) dpi"
                ))
            }
            if let profile = props[kCGImagePropertyProfileName as String] as? String {
                entries.append(MetadataEntry(category: .technical, key: "Color Profile", rawKey: "ProfileName", value: profile))
            }
            if let model = props[kCGImagePropertyColorModel as String] as? String {
                entries.append(MetadataEntry(category: .technical, key: "Color Model", rawKey: "ColorModel", value: model))
            }
            if let depth = props[kCGImagePropertyDepth as String] as? NSNumber {
                entries.append(MetadataEntry(category: .technical, key: "Bit Depth", rawKey: "Depth", value: "\(depth.intValue)-bit"))
            }
            if let hasAlpha = props[kCGImagePropertyHasAlpha as String] as? Bool {
                entries.append(MetadataEntry(category: .technical, key: "Has Alpha Channel", rawKey: "HasAlpha", value: hasAlpha ? "Yes" : "No"))
            }
            if let orientation = props[kCGImagePropertyOrientation as String] as? NSNumber {
                entries.append(MetadataEntry(
                    category: .technical,
                    key: "Orientation",
                    rawKey: "Orientation",
                    value: describeOrientation(orientation.intValue)
                ))
            }

            // GPS dictionary (formatted decimal degrees + raw fields)
            if let gps = props[kCGImagePropertyGPSDictionary as String] as? [String: Any], !gps.isEmpty {
                if let lat = (gps[kCGImagePropertyGPSLatitude as String] as? NSNumber)?.doubleValue,
                   let lon = (gps[kCGImagePropertyGPSLongitude as String] as? NSNumber)?.doubleValue {
                    let latRef = (gps[kCGImagePropertyGPSLatitudeRef as String] as? String) ?? "N"
                    let lonRef = (gps[kCGImagePropertyGPSLongitudeRef as String] as? String) ?? "E"
                    let signedLat = latRef.uppercased() == "S" ? -lat : lat
                    let signedLon = lonRef.uppercased() == "W" ? -lon : lon
                    entries.append(MetadataEntry(
                        category: .privacy,
                        key: "GPS Coordinates",
                        rawKey: "GPS · Coordinates",
                        value: String(format: "%.6f, %.6f (%@ / %@)", signedLat, signedLon, latRef, lonRef),
                        isPrivacySensitive: true
                    ))
                }
                for (key, value) in gps.sorted(by: { $0.key < $1.key }) {
                    let text = formatPropertyValue(value)
                    guard !text.isEmpty else { continue }
                    entries.append(MetadataEntry(
                        category: .privacy,
                        key: "GPS · \(key)",
                        rawKey: "{GPS} · \(key)",
                        value: text,
                        isPrivacySensitive: true
                    ))
                }
            }

            // TIFF & EXIF camera properties
            if let tiff = props[kCGImagePropertyTIFFDictionary as String] as? [String: Any] {
                for (key, value) in tiff.sorted(by: { $0.key < $1.key }) {
                    let text = formatPropertyValue(value)
                    guard !text.isEmpty else { continue }
                    let sensitive = ["Artist", "Copyright", "HostComputer", "Make", "Model", "Software"].contains(key)
                    entries.append(MetadataEntry(
                        category: .camera,
                        key: "TIFF · \(key)",
                        rawKey: "{TIFF} · \(key)",
                        value: text,
                        isPrivacySensitive: sensitive
                    ))
                }
            }

            if let exif = props[kCGImagePropertyExifDictionary as String] as? [String: Any] {
                for (key, value) in exif.sorted(by: { $0.key < $1.key }) {
                    let text = formatPropertyValue(value)
                    guard !text.isEmpty else { continue }
                    let sensitive = ["BodySerialNumber", "CameraOwnerName", "LensSerialNumber", "UserComment", "DateTimeOriginal", "DateTimeDigitized"].contains(key)
                    entries.append(MetadataEntry(
                        category: .camera,
                        key: "EXIF · \(key)",
                        rawKey: "{Exif} · \(key)",
                        value: text,
                        isPrivacySensitive: sensitive
                    ))
                }
            }

            if let exifAux = props[kCGImagePropertyExifAuxDictionary as String] as? [String: Any] {
                for (key, value) in exifAux.sorted(by: { $0.key < $1.key }) {
                    let text = formatPropertyValue(value)
                    guard !text.isEmpty else { continue }
                    let sensitive = key.localizedCaseInsensitiveContains("serial") || key.localizedCaseInsensitiveContains("owner")
                    entries.append(MetadataEntry(
                        category: .camera,
                        key: "EXIF Aux · \(key)",
                        rawKey: "{ExifAux} · \(key)",
                        value: text,
                        isPrivacySensitive: sensitive
                    ))
                }
            }

            // IPTC
            if let iptc = props[kCGImagePropertyIPTCDictionary as String] as? [String: Any] {
                for (key, value) in iptc.sorted(by: { $0.key < $1.key }) {
                    let text = formatPropertyValue(value)
                    guard !text.isEmpty else { continue }
                    let sensitive = ["Byline", "Contact", "City", "SubLocation", "Province/State", "Country/PrimaryLocationName", "Writer/Editor"].contains(key)
                    entries.append(MetadataEntry(
                        category: .iptcXMP,
                        key: "IPTC · \(key)",
                        rawKey: "{IPTC} · \(key)",
                        value: text,
                        isPrivacySensitive: sensitive
                    ))
                }
            }

            // Remaining dictionaries (PNG, GIF, JFIF, MakerApple, etc.)
            let handledTopLevel: Set<String> = [
                kCGImagePropertyPixelWidth as String,
                kCGImagePropertyPixelHeight as String,
                kCGImagePropertyDPIWidth as String,
                kCGImagePropertyDPIHeight as String,
                kCGImagePropertyProfileName as String,
                kCGImagePropertyColorModel as String,
                kCGImagePropertyDepth as String,
                kCGImagePropertyHasAlpha as String,
                kCGImagePropertyOrientation as String,
                kCGImagePropertyGPSDictionary as String,
                kCGImagePropertyTIFFDictionary as String,
                kCGImagePropertyExifDictionary as String,
                kCGImagePropertyExifAuxDictionary as String,
                kCGImagePropertyIPTCDictionary as String,
            ]
            for (key, value) in props.sorted(by: { $0.key < $1.key }) where !handledTopLevel.contains(key) {
                let cleanGroup = key.trimmingCharacters(in: CharacterSet(charactersIn: "{}"))
                if let nested = value as? [String: Any] {
                    for (subKey, subVal) in nested.sorted(by: { $0.key < $1.key }) {
                        let text = formatPropertyValue(subVal)
                        guard !text.isEmpty else { continue }
                        entries.append(MetadataEntry(
                            category: .other,
                            key: "\(cleanGroup) · \(subKey)",
                            rawKey: "\(key) · \(subKey)",
                            value: text
                        ))
                    }
                } else {
                    let text = formatPropertyValue(value)
                    guard !text.isEmpty else { continue }
                    entries.append(MetadataEntry(category: .other, key: cleanGroup, rawKey: key, value: text))
                }
            }
        }

        // XMP tags via CGImageMetadata (captures XMP namespaces omitted from CopyPropertiesAtIndex)
        if let cgMetadata = CGImageSourceCopyMetadataAtIndex(source, 0, nil) {
            var xmpTags: [(String, String)] = []
            CGImageMetadataEnumerateTagsUsingBlock(cgMetadata, nil, [kCGImageMetadataEnumerateRecursively: true] as CFDictionary) { path, tag in
                let pathStr = path as String
                guard let value = CGImageMetadataTagCopyValue(tag) else { return true }
                // Skip container arrays/structs; recursive walk visits their leaf values.
                let tagType = CGImageMetadataTagGetType(tag)
                guard tagType != .structure && tagType != .arrayUnordered && tagType != .arrayOrdered && tagType != .alternateArray else {
                    return true
                }
                let text = formatPropertyValue(value)
                if !text.isEmpty, xmpTags.count < 250 {
                    xmpTags.append((pathStr, text))
                }
                return true
            }
            for (path, value) in xmpTags {
                let sensitive = isSensitiveXMPKey(path)
                entries.append(MetadataEntry(
                    category: .iptcXMP,
                    key: "XMP · \(path)",
                    rawKey: "XMP · \(path)",
                    value: value,
                    isPrivacySensitive: sensitive
                ))
            }
        }

        if !SafetyLimits.isDecodable(source, at: 0) {
            warnings.append("Image dimensions exceed the decoding safety limit; showing header metadata only.")
        }
        return (entries, warnings)
    }

    // MARK: - PDF Metadata

    private static func readPDFMetadata(url: URL) -> (entries: [MetadataEntry], warnings: [String]) {
        guard let document = CGPDFDocument(url as CFURL) else {
            return ([], ["Could not read PDF structure."])
        }
        var major: Int32 = 0, minor: Int32 = 0
        document.getVersion(majorVersion: &major, minorVersion: &minor)

        var entries: [MetadataEntry] = [
            MetadataEntry(category: .technical, key: "PDF Version", rawKey: "PDF · Version", value: "\(major).\(minor)"),
            MetadataEntry(category: .technical, key: "Pages", rawKey: "PDF · Pages", value: String(document.numberOfPages)),
            MetadataEntry(category: .technical, key: "Encrypted", rawKey: "PDF · Encrypted", value: document.isEncrypted ? "Yes" : "No"),
        ]
        var warnings: [String] = []

        if !document.isUnlocked {
            warnings.append("PDF is password-protected; encrypted content and metadata streams cannot be inspected.")
            return (entries, warnings)
        }

        if let page = document.page(at: 1) {
            let box = page.getBoxRect(.mediaBox)
            entries.append(MetadataEntry(
                category: .technical,
                key: "Page 1 Size",
                rawKey: "PDF · MediaBox",
                value: String(format: "%.1f × %.1f pt (%.2f × %.2f in)", box.width, box.height, box.width / 72, box.height / 72)
            ))
        }

        // Info dictionary
        if let info = document.info {
            let infoKeys: [(key: String, label: String, sensitive: Bool, isDate: Bool)] = [
                ("Title", "Title", false, false),
                ("Author", "Author", true, false),
                ("Subject", "Subject", false, false),
                ("Keywords", "Keywords", false, false),
                ("Creator", "Creator Application", true, false),
                ("Producer", "PDF Producer", false, false),
                ("CreationDate", "Created", false, true),
                ("ModDate", "Modified", false, true),
                ("Trapped", "Trapped", false, false),
            ]
            for spec in infoKeys {
                var pdfString: CGPDFStringRef?
                if CGPDFDictionaryGetString(info, spec.key, &pdfString), let pdfString,
                   let text = CGPDFStringCopyTextString(pdfString) as String? {
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { continue }
                    entries.append(MetadataEntry(
                        category: .document,
                        key: spec.label,
                        rawKey: "PDF Info · /\(spec.key)",
                        value: spec.isDate ? formatPDFDate(trimmed) : trimmed,
                        isPrivacySensitive: spec.sensitive
                    ))
                }
            }
        }

        // Catalog /Metadata XMP stream (bounded and XXE-safe)
        if let catalog = document.catalog {
            var metaStream: CGPDFStreamRef?
            if CGPDFDictionaryGetStream(catalog, "Metadata", &metaStream), let metaStream {
                var length: CGPDFInteger = 0
                let hasLength = CGPDFStreamGetDictionary(metaStream).map {
                    CGPDFDictionaryGetInteger($0, "Length", &length)
                } ?? false
                if !hasLength || (length > 0 && length <= SafetyLimits.maxMetadataPayloadBytes) {
                    var format = CGPDFDataFormat.raw
                    if let xmpData = CGPDFStreamCopyData(metaStream, &format) as Data?,
                       xmpData.count <= SafetyLimits.maxMetadataPayloadBytes {
                        for (key, value) in SafeXMLReader.parseXMPPacket(xmpData).prefix(150) {
                            entries.append(MetadataEntry(
                                category: .iptcXMP,
                                key: "XMP · \(key)",
                                rawKey: "PDF /Metadata · \(key)",
                                value: value,
                                isPrivacySensitive: isSensitiveXMPKey(key)
                            ))
                        }
                    }
                } else {
                    warnings.append("PDF catalog XMP stream exceeded safety size limit and was skipped.")
                }
            }
        }

        // Check if embedded JPEG streams carry EXIF/GPS/XMP metadata
        let embeddedCount = countEmbeddedJPEGsWithMetadata(in: document)
        if embeddedCount > 0 {
            entries.append(MetadataEntry(
                category: .privacy,
                key: "Embedded Images with Metadata",
                rawKey: "PDF · EmbeddedJPEGMetadata",
                value: "\(embeddedCount) embedded JPEG image(s) still carry EXIF, GPS, or XMP tags.",
                isPrivacySensitive: true
            ))
        }

        return (entries, warnings)
    }

    /// Safely inspects embedded JPEG XObjects (recursing into Form XObjects, skipping non-JPEG raw streams).
    private static func countEmbeddedJPEGsWithMetadata(in document: CGPDFDocument) -> Int {
        var seen = Set<OpaquePointer>()
        var count = 0

        func scan(_ resources: CGPDFDictionaryRef, depth: Int) {
            guard depth < 8 else { return }
            var xObjects: CGPDFDictionaryRef?
            guard CGPDFDictionaryGetDictionary(resources, "XObject", &xObjects), let xObjects else { return }
            CGPDFDictionaryApplyBlock(xObjects, { _, object, _ in
                var stream: CGPDFStreamRef?
                guard CGPDFObjectGetValue(object, .stream, &stream), let stream,
                      let dict = CGPDFStreamGetDictionary(stream)
                else { return true }
                var subtype: UnsafePointer<CChar>?
                guard CGPDFDictionaryGetName(dict, "Subtype", &subtype), let subtype else { return true }
                switch String(cString: subtype) {
                case "Image":
                    guard seen.insert(stream.rawValue).inserted else { return true }
                    // Check filter name before copying data so raw Flate streams aren't unnecessarily inflated.
                    var filterName: UnsafePointer<CChar>?
                    if CGPDFDictionaryGetName(dict, "Filter", &filterName), let filterName,
                       String(cString: filterName) == "DCTDecode" {
                        var format = CGPDFDataFormat.raw
                        if let data = CGPDFStreamCopyData(stream, &format) as Data?,
                           format == .jpegEncoded,
                           PDFMetadataScrubber.hasIdentifyingSegments(data) {
                            count += 1
                        }
                    }
                case "Form":
                    var nested: CGPDFDictionaryRef?
                    if CGPDFDictionaryGetDictionary(dict, "Resources", &nested), let nested {
                        scan(nested, depth: depth + 1)
                    }
                default:
                    break
                }
                return true
            }, nil)
        }

        let maxPages = min(document.numberOfPages, SafetyLimits.maxRasterizedPages)
        for number in 1...max(1, maxPages) {
            guard let page = document.page(at: number) else { continue }
            var node: CGPDFDictionaryRef? = page.dictionary
            var hops = 0
            while let current = node, hops < 32 {
                var resources: CGPDFDictionaryRef?
                if CGPDFDictionaryGetDictionary(current, "Resources", &resources), let resources {
                    scan(resources, depth: 0)
                    break
                }
                var parent: CGPDFDictionaryRef?
                node = CGPDFDictionaryGetDictionary(current, "Parent", &parent) ? parent : nil
                hops += 1
            }
        }
        return count
    }

    // MARK: - Formatting helpers

    private static func isSensitiveXMPKey(_ key: String) -> Bool {
        let lower = key.lowercased()
        return lower.contains("gps")
            || lower.contains("creator")
            || lower.contains("author")
            || lower.contains("owner")
            || lower.contains("serial")
            || lower.contains("location")
            || lower.contains("city")
            || lower.contains("country")
            || lower.contains("email")
            || lower.contains("phone")
    }

    private static func describeOrientation(_ raw: Int) -> String {
        switch raw {
        case 1: "1 (Up · Normal)"
        case 2: "2 (Up Mirrored)"
        case 3: "3 (Down · 180°)"
        case 4: "4 (Down Mirrored)"
        case 5: "5 (Left Mirrored)"
        case 6: "6 (Right · 90° CW)"
        case 7: "7 (Right Mirrored)"
        case 8: "8 (Left · 90° CCW)"
        default: "\(raw)"
        }
    }

    private static func formatPropertyValue(_ value: Any) -> String {
        if let array = value as? [Any] {
            return array.prefix(12).map { "\($0)" }.joined(separator: ", ")
        }
        if let data = value as? Data {
            return "\(data.count) bytes"
        }
        if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
            return number.boolValue ? "Yes" : "No"
        }
        return "\(value)".trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Formats PDF dates (`D:YYYYMMDDHHmmSSOHH'mm'`) into a readable date string when valid.
    private static func formatPDFDate(_ raw: String) -> String {
        let stripped = raw.hasPrefix("D:") ? String(raw.dropFirst(2)) : raw
        let digits = String(stripped.prefix(14))
        guard digits.count >= 8, digits.allSatisfy(\.isNumber) else { return raw }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = digits.count == 14 ? "yyyyMMddHHmmss" : "yyyyMMdd"
        if let date = formatter.date(from: digits) {
            return "\(date.formatted(date: .abbreviated, time: digits.count == 14 ? .standard : .omitted)) (\(raw))"
        }
        return raw
    }
}
