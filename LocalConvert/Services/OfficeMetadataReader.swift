import AppKit
import Compression
import Foundation
import UniformTypeIdentifiers

/// Zero-dependency, sandbox-safe metadata reader for Word (`.docx`, `.doc`) and document
/// formats (`.odt`, `.rtf`, `.rtfd`, `.pages`, `.txt`, `.md`).
///
/// ZIP-based documents (`.docx`, `.odt`, `.pages`) are read directly from their Central Directory
/// in memory with strict byte ceilings (`SafetyLimits.maxMetadataPayloadBytes`) and parsed with
/// `XMLParser` (`shouldResolveExternalEntities = false` to prevent XXE). Nothing is extracted to disk.
enum OfficeMetadataReader {
    static let docxType = UTType(filenameExtension: "docx") ?? UTType("org.openxmlformats.wordprocessingml.document")!
    static let docmType = UTType(filenameExtension: "docm")
    static let dotxType = UTType(filenameExtension: "dotx")
    static let docType = UTType(filenameExtension: "doc") ?? UTType("com.microsoft.word.doc")!
    static let odtType = UTType(filenameExtension: "odt") ?? UTType("org.oasis-open.opendocument.text")!
    static let pagesType = UTType(filenameExtension: "pages") ?? UTType("com.apple.iwork.pages.sffpages")!
    static let markdownType = UTType(filenameExtension: "md")

    static func isDocumentType(_ type: UTType, url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if ["docx", "docm", "dotx", "doc", "odt", "rtf", "rtfd", "pages", "txt", "md", "markdown"].contains(ext) {
            return true
        }
        return type.conforms(to: docxType)
            || type.conforms(to: docType)
            || type.conforms(to: odtType)
            || type.conforms(to: pagesType)
            || type.conforms(to: .rtf)
            || type.conforms(to: .rtfd)
            || type.conforms(to: .plainText)
    }

    static func kindLabel(for type: UTType?, url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "docx", "docm", "dotx": return "Microsoft Word Document (.\(url.pathExtension.lowercased()))"
        case "doc": return "Microsoft Word 97–2003 Document (.doc)"
        case "odt": return "OpenDocument Text (.odt)"
        case "rtf": return "Rich Text Document (.rtf)"
        case "rtfd": return "Rich Text Bundle (.rtfd)"
        case "pages": return "Apple Pages Document (.pages)"
        case "md", "markdown": return "Markdown Document"
        case "txt": return "Plain Text Document"
        default: return type?.localizedDescription ?? "Document"
        }
    }

    static func read(url: URL, type: UTType?, byteCount: Int64) -> (entries: [MetadataEntry], warnings: [String]) {
        guard byteCount <= SafetyLimits.maxDocumentInspectionBytes else {
            return ([], ["Document exceeds the \(ByteCount.format(SafetyLimits.maxDocumentInspectionBytes)) inspection safety limit."])
        }
        let ext = url.pathExtension.lowercased()
        if ["docx", "docm", "dotx"].contains(ext) || type?.conforms(to: docxType) == true {
            return readDOCX(url: url)
        }
        if ext == "odt" || type?.conforms(to: odtType) == true {
            return readODT(url: url)
        }
        if ext == "pages" || type?.conforms(to: pagesType) == true {
            return readPages(url: url)
        }
        if ext == "doc" || type?.conforms(to: docType) == true {
            return readAttributedDocument(url: url, documentType: .docFormat)
        }
        if ext == "rtf" || type?.conforms(to: .rtf) == true {
            return readAttributedDocument(url: url, documentType: .rtf)
        }
        if ext == "rtfd" || type?.conforms(to: .rtfd) == true {
            return readAttributedDocument(url: url, documentType: .rtfd)
        }
        return readPlainText(url: url, byteCount: byteCount)
    }

    // MARK: - Word (.docx)

    private static func readDOCX(url: URL) -> (entries: [MetadataEntry], warnings: [String]) {
        let targets: Set<String> = ["docProps/core.xml", "docProps/app.xml", "docProps/custom.xml"]
        let extracted = SafeZipReader.extractEntries(from: url, matching: targets)
        var entries: [MetadataEntry] = []
        var warnings = extracted.warnings

        if let coreData = extracted.files["docProps/core.xml"] {
            let tags = SafeXMLReader.parseSimpleElements(coreData)
            let coreMap: [(xmlKey: String, label: String, sensitive: Bool)] = [
                ("title", "Title", false),
                ("subject", "Subject", false),
                ("creator", "Author", true),
                ("lastModifiedBy", "Last Modified By", true),
                ("keywords", "Keywords", false),
                ("description", "Description", false),
                ("category", "Category", false),
                ("contentStatus", "Status", false),
                ("revision", "Revision", false),
                ("created", "Created", false),
                ("modified", "Modified", false),
                ("lastPrinted", "Last Printed", false),
                ("language", "Language", false),
            ]
            for spec in coreMap {
                if let value = tags.first(where: { $0.localName == spec.xmlKey })?.value, !value.isEmpty {
                    entries.append(MetadataEntry(
                        category: .document,
                        key: spec.label,
                        rawKey: "docProps/core.xml · \(spec.xmlKey)",
                        value: formatISODateIfApplicable(value),
                        isPrivacySensitive: spec.sensitive
                    ))
                }
            }
        }

        if let appData = extracted.files["docProps/app.xml"] {
            let tags = SafeXMLReader.parseSimpleElements(appData)
            let appMap: [(xmlKey: String, label: String, sensitive: Bool)] = [
                ("Application", "Application", false),
                ("AppVersion", "Application Version", false),
                ("Company", "Company", true),
                ("Manager", "Manager", true),
                ("Template", "Template", false),
                ("TotalTime", "Total Editing Time (min)", false),
                ("Pages", "Pages", false),
                ("Words", "Words", false),
                ("Characters", "Characters", false),
                ("CharactersWithSpaces", "Characters (with Spaces)", false),
                ("Paragraphs", "Paragraphs", false),
                ("Lines", "Lines", false),
                ("DocSecurity", "Document Security Flag", false),
            ]
            for spec in appMap {
                if let value = tags.first(where: { $0.localName == spec.xmlKey })?.value, !value.isEmpty {
                    entries.append(MetadataEntry(
                        category: .document,
                        key: spec.label,
                        rawKey: "docProps/app.xml · \(spec.xmlKey)",
                        value: value,
                        isPrivacySensitive: spec.sensitive
                    ))
                }
            }
        }

        if let customData = extracted.files["docProps/custom.xml"] {
            for prop in SafeXMLReader.parseDOCXCustomProperties(customData) {
                entries.append(MetadataEntry(
                    category: .other,
                    key: prop.name,
                    rawKey: "docProps/custom.xml · \(prop.name)",
                    value: prop.value,
                    isPrivacySensitive: false
                ))
            }
        }

        if entries.isEmpty && warnings.isEmpty {
            warnings.append("No Office metadata properties (docProps/*.xml) were found inside this archive.")
        }
        return (entries, warnings)
    }

    // MARK: - OpenDocument (.odt)

    private static func readODT(url: URL) -> (entries: [MetadataEntry], warnings: [String]) {
        let extracted = SafeZipReader.extractEntries(from: url, matching: ["meta.xml"])
        var entries: [MetadataEntry] = []
        var warnings = extracted.warnings

        if let metaData = extracted.files["meta.xml"] {
            let parsed = SafeXMLReader.parseODTMeta(metaData)
            let map: [(xmlKey: String, label: String, sensitive: Bool)] = [
                ("title", "Title", false),
                ("subject", "Subject", false),
                ("description", "Description", false),
                ("initial-creator", "Initial Creator", true),
                ("creator", "Last Modified By", true),
                ("keyword", "Keywords", false),
                ("generator", "Generator", false),
                ("creation-date", "Created", false),
                ("date", "Modified", false),
                ("editing-cycles", "Editing Cycles", false),
                ("editing-duration", "Editing Duration", false),
                ("language", "Language", false),
            ]
            for spec in map {
                let values = parsed.elements.filter { $0.localName == spec.xmlKey }.map(\.value).filter { !$0.isEmpty }
                if !values.isEmpty {
                    let joined = values.map(formatISODateIfApplicable).joined(separator: ", ")
                    entries.append(MetadataEntry(
                        category: .document,
                        key: spec.label,
                        rawKey: "meta.xml · \(spec.xmlKey)",
                        value: joined,
                        isPrivacySensitive: spec.sensitive
                    ))
                }
            }
            for (statKey, statValue) in parsed.statistics.sorted(by: { $0.key < $1.key }) {
                entries.append(MetadataEntry(
                    category: .document,
                    key: prettifyODTStat(statKey),
                    rawKey: "meta.xml · \(statKey)",
                    value: statValue
                ))
            }
            for (name, value) in parsed.userDefined {
                entries.append(MetadataEntry(
                    category: .other,
                    key: name,
                    rawKey: "meta.xml · user-defined · \(name)",
                    value: value
                ))
            }
        } else if warnings.isEmpty {
            warnings.append("No meta.xml entry was found inside this OpenDocument file.")
        }
        return (entries, warnings)
    }

    // MARK: - Apple Pages (.pages)

    private static func readPages(url: URL) -> (entries: [MetadataEntry], warnings: [String]) {
        var entries: [MetadataEntry] = []
        var warnings: [String] = []
        var plistData: Data?

        let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
        if isDirectory {
            let propURL = url.appending(path: "Metadata/Properties.plist")
            if let size = (try? FileStorageService.byteCount(at: propURL)),
               size <= Int64(SafetyLimits.maxMetadataPayloadBytes) {
                plistData = try? Data(contentsOf: propURL)
            }
        } else {
            let extracted = SafeZipReader.extractEntries(from: url, matching: ["Metadata/Properties.plist", "Metadata/BuildVersionHistory.plist"])
            warnings.append(contentsOf: extracted.warnings)
            plistData = extracted.files["Metadata/Properties.plist"]
            if let historyData = extracted.files["Metadata/BuildVersionHistory.plist"],
               let history = try? PropertyListSerialization.propertyList(from: historyData, format: nil) as? [String],
               !history.isEmpty {
                entries.append(MetadataEntry(
                    category: .document,
                    key: "Build Version History",
                    rawKey: "Metadata/BuildVersionHistory.plist",
                    value: history.joined(separator: " → ")
                ))
            }
        }

        if let plistData,
           let dict = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any] {
            for (key, value) in dict.sorted(by: { $0.key < $1.key }) {
                let text = formatPlistValue(value)
                guard !text.isEmpty else { continue }
                let sensitive = key.localizedCaseInsensitiveContains("author") || key.localizedCaseInsensitiveContains("creator")
                entries.append(MetadataEntry(
                    category: .document,
                    key: key,
                    rawKey: "Metadata/Properties.plist · \(key)",
                    value: text,
                    isPrivacySensitive: sensitive
                ))
            }
        }
        if entries.isEmpty && warnings.isEmpty {
            warnings.append("Apple Pages stores most document internals in proprietary IWA archives; showing available package and filesystem metadata.")
        }
        return (entries, warnings)
    }

    // MARK: - Legacy Word (.doc) & Rich Text (.rtf / .rtfd)

    private static func readAttributedDocument(
        url: URL,
        documentType: NSAttributedString.DocumentType
    ) -> (entries: [MetadataEntry], warnings: [String]) {
        var entries: [MetadataEntry] = []
        var warnings: [String] = []
        var attributes: NSDictionary?

        do {
            let attributed = try NSAttributedString(
                url: url,
                options: [.documentType: documentType],
                documentAttributes: &attributes
            )
            let text = attributed.string
            let words = text.split(whereSeparator: \.isWhitespace).count
            entries.append(MetadataEntry(category: .document, key: "Words (estimated)", rawKey: "Text · Words", value: words.formatted(.number)))
            entries.append(MetadataEntry(category: .document, key: "Characters", rawKey: "Text · Characters", value: text.count.formatted(.number)))
        } catch {
            warnings.append("Could not parse document properties (\(error.localizedDescription)).")
            return (entries, warnings)
        }

        guard let docAttrs = attributes as? [NSAttributedString.DocumentAttributeKey: Any] else {
            return (entries, warnings)
        }
        let keySpecs: [(NSAttributedString.DocumentAttributeKey, String, Bool)] = [
            (.title, "Title", false),
            (.author, "Author", true),
            (.editor, "Last Modified By", true),
            (.subject, "Subject", false),
            (.company, "Company", true),
            (.manager, "Manager", true),
            (.category, "Category", false),
            (.copyright, "Copyright", false),
            (.comment, "Comments", false),
            (.keywords, "Keywords", false),
            (.creationTime, "Created", false),
            (.modificationTime, "Modified", false),
            (.readOnly, "Read-Only", false),
        ]
        for (attrKey, label, sensitive) in keySpecs {
            guard let raw = docAttrs[attrKey] else { continue }
            let formatted = formatDocumentAttribute(raw)
            guard !formatted.isEmpty else { continue }
            entries.append(MetadataEntry(
                category: .document,
                key: label,
                rawKey: "DocumentAttribute · \(attrKey.rawValue)",
                value: formatted,
                isPrivacySensitive: sensitive
            ))
        }
        return (entries, warnings)
    }

    // MARK: - Plain Text / Markdown

    private static func readPlainText(url: URL, byteCount: Int64) -> (entries: [MetadataEntry], warnings: [String]) {
        guard byteCount <= 20 * 1024 * 1024 else {
            return ([], ["Text file exceeds 20 MB; skipped content statistics."])
        }
        var usedEncoding: String.Encoding = .utf8
        guard let text = try? String(contentsOf: url, usedEncoding: &usedEncoding) else {
            return ([], ["Could not decode text encoding."])
        }
        let lines = text.isEmpty ? 0 : text.components(separatedBy: .newlines).count
        let words = text.split(whereSeparator: \.isWhitespace).count
        return ([
            MetadataEntry(category: .technical, key: "Text Encoding", rawKey: "Text · Encoding", value: usedEncoding.description),
            MetadataEntry(category: .document, key: "Lines", rawKey: "Text · Lines", value: lines.formatted(.number)),
            MetadataEntry(category: .document, key: "Words", rawKey: "Text · Words", value: words.formatted(.number)),
            MetadataEntry(category: .document, key: "Characters", rawKey: "Text · Characters", value: text.count.formatted(.number)),
        ], [])
    }

    // MARK: - Formatting helpers

    private static func formatISODateIfApplicable(_ value: String) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: value) {
            return date.formatted(date: .abbreviated, time: .standard)
        }
        formatter.formatOptions = [.withInternetDateTime]
        if let date = formatter.date(from: value) {
            return date.formatted(date: .abbreviated, time: .standard)
        }
        return value
    }

    private static func prettifyODTStat(_ raw: String) -> String {
        let stripped = raw.replacingOccurrences(of: "meta:", with: "")
        return stripped
            .split(separator: "-")
            .map { $0.capitalized }
            .joined(separator: " ")
    }

    private static func formatPlistValue(_ value: Any) -> String {
        if let date = value as? Date { return date.formatted(date: .abbreviated, time: .standard) }
        if let array = value as? [Any] { return array.prefix(12).map { "\($0)" }.joined(separator: ", ") }
        if let data = value as? Data { return "\(data.count) bytes" }
        return "\(value)"
    }

    private static func formatDocumentAttribute(_ value: Any) -> String {
        if let date = value as? Date { return date.formatted(date: .abbreviated, time: .standard) }
        if let array = value as? [String] { return array.joined(separator: ", ") }
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue ? "Yes" : "No" }
            return number.stringValue
        }
        return "\(value)".trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Safe in-memory ZIP reader (Central Directory only, zero disk extraction)

enum SafeZipReader {
    struct ExtractionResult {
        var files: [String: Data] = [:]
        var warnings: [String] = []
    }

    private struct CentralEntry {
        let name: String
        let method: UInt16
        let compressedSize: UInt64
        let uncompressedSize: UInt64
        let localHeaderOffset: UInt64
    }

    static func extractEntries(from url: URL, matching targetPaths: Set<String>) -> ExtractionResult {
        var result = ExtractionResult()
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            result.warnings.append("Could not open archive for reading.")
            return result
        }
        defer { try? handle.close() }

        guard let fileSize = (try? handle.seekToEnd()), fileSize >= 22 else {
            result.warnings.append("File is not a valid ZIP archive.")
            return result
        }

        // Locate End of Central Directory (EOCD) signature 0x06054b50 in the trailing 65 KB.
        let tailWindow = min(fileSize, 65_557)
        let tailStart = fileSize - tailWindow
        guard (try? handle.seek(toOffset: tailStart)) != nil,
              let tailData = try? handle.read(upToCount: Int(tailWindow)),
              let eocdOffsetInTail = findEOCD(in: tailData)
        else {
            result.warnings.append("Could not locate ZIP directory inside document.")
            return result
        }

        let totalEntries = Int(readUInt16LE(tailData, at: eocdOffsetInTail + 10))
        let cdSize = UInt64(readUInt32LE(tailData, at: eocdOffsetInTail + 12))
        let cdOffset = UInt64(readUInt32LE(tailData, at: eocdOffsetInTail + 16))

        guard totalEntries <= SafetyLimits.maxZipEntries else {
            result.warnings.append("Archive contains more than \(SafetyLimits.maxZipEntries) entries; skipped for safety.")
            return result
        }
        guard cdSize <= 32 * 1024 * 1024,
              cdOffset <= fileSize,
              cdSize <= fileSize - cdOffset,
              (try? handle.seek(toOffset: cdOffset)) != nil,
              let cdData = try? handle.read(upToCount: Int(cdSize))
        else {
            result.warnings.append("ZIP central directory header is out of bounds.")
            return result
        }

        var cursor = 0
        var matched: [CentralEntry] = []
        var parsedEntries = 0
        while cursor + 46 <= cdData.count, parsedEntries < totalEntries {
            guard readUInt32LE(cdData, at: cursor) == 0x0201_4B50 else { break }
            let method = readUInt16LE(cdData, at: cursor + 10)
            let compressedSize = UInt64(readUInt32LE(cdData, at: cursor + 20))
            let uncompressedSize = UInt64(readUInt32LE(cdData, at: cursor + 24))
            let nameLen = Int(readUInt16LE(cdData, at: cursor + 28))
            let extraLen = Int(readUInt16LE(cdData, at: cursor + 30))
            let commentLen = Int(readUInt16LE(cdData, at: cursor + 32))
            let localOffset = UInt64(readUInt32LE(cdData, at: cursor + 42))

            let headerEnd = cursor + 46 + nameLen + extraLen + commentLen
            guard headerEnd <= cdData.count else { break }
            let nameRange = (cursor + 46)..<(cursor + 46 + nameLen)
            let name = String(decoding: cdData[nameRange], as: UTF8.self)
            if targetPaths.contains(name) {
                matched.append(CentralEntry(
                    name: name,
                    method: method,
                    compressedSize: compressedSize,
                    uncompressedSize: uncompressedSize,
                    localHeaderOffset: localOffset
                ))
            }
            cursor = headerEnd
            parsedEntries += 1
        }

        for entry in matched {
            guard entry.uncompressedSize <= UInt64(SafetyLimits.maxMetadataPayloadBytes),
                  entry.compressedSize <= UInt64(SafetyLimits.maxMetadataPayloadBytes)
            else {
                result.warnings.append("Skipped \(entry.name): declared size exceeds the \(ByteCount.format(Int64(SafetyLimits.maxMetadataPayloadBytes))) safety limit.")
                continue
            }
            guard entry.localHeaderOffset + 30 <= fileSize,
                  (try? handle.seek(toOffset: entry.localHeaderOffset)) != nil,
                  let localHeader = try? handle.read(upToCount: 30),
                  localHeader.count == 30,
                  readUInt32LE(localHeader, at: 0) == 0x0403_4B50
            else { continue }

            let localNameLen = UInt64(readUInt16LE(localHeader, at: 26))
            let localExtraLen = UInt64(readUInt16LE(localHeader, at: 28))
            let dataStart = entry.localHeaderOffset + 30 + localNameLen + localExtraLen
            guard dataStart <= fileSize,
                  entry.compressedSize <= fileSize - dataStart,
                  (try? handle.seek(toOffset: dataStart)) != nil,
                  let rawBytes = try? handle.read(upToCount: Int(entry.compressedSize)),
                  UInt64(rawBytes.count) == entry.compressedSize
            else { continue }

            switch entry.method {
            case 0: // Stored
                result.files[entry.name] = rawBytes
            case 8: // Deflate (raw deflate stream -> COMPRESSION_ZLIB in Apple Compression framework)
                if let inflated = inflateRawDeflate(rawBytes, expectedSize: Int(entry.uncompressedSize)) {
                    result.files[entry.name] = inflated
                } else {
                    result.warnings.append("Could not decompress \(entry.name).")
                }
            default:
                result.warnings.append("Unsupported ZIP compression method (\(entry.method)) for \(entry.name).")
            }
        }
        return result
    }

    private static func findEOCD(in data: Data) -> Int? {
        guard data.count >= 22 else { return nil }
        for offset in stride(from: data.count - 22, through: 0, by: -1) {
            if readUInt32LE(data, at: offset) == 0x0605_4B50 {
                let commentLen = Int(readUInt16LE(data, at: offset + 20))
                if offset + 22 + commentLen == data.count {
                    return offset
                }
            }
        }
        return nil
    }

    private static func inflateRawDeflate(_ compressed: Data, expectedSize: Int) -> Data? {
        if expectedSize == 0 { return Data() }
        // Allocate at most maxMetadataPayloadBytes + 1 so any bomb that lied about its header fails cleanly.
        let capacity = min(max(expectedSize, 1024), SafetyLimits.maxMetadataPayloadBytes) + 1
        var output = Data(count: capacity)
        let decodedCount: Int = compressed.withUnsafeBytes { src in
            output.withUnsafeMutableBytes { dst in
                guard let srcBase = src.bindMemory(to: UInt8.self).baseAddress,
                      let dstBase = dst.bindMemory(to: UInt8.self).baseAddress
                else { return 0 }
                return compression_decode_buffer(
                    dstBase, capacity,
                    srcBase, compressed.count,
                    nil,
                    COMPRESSION_ZLIB
                )
            }
        }
        guard decodedCount > 0, decodedCount <= SafetyLimits.maxMetadataPayloadBytes else { return nil }
        output.count = decodedCount
        return output
    }

    private static func readUInt16LE(_ data: Data, at offset: Int) -> UInt16 {
        let base = data.startIndex + offset
        return UInt16(data[base]) | (UInt16(data[base + 1]) << 8)
    }

    private static func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        let base = data.startIndex + offset
        return UInt32(data[base])
            | (UInt32(data[base + 1]) << 8)
            | (UInt32(data[base + 2]) << 16)
            | (UInt32(data[base + 3]) << 24)
    }
}

// MARK: - XXE-safe XML metadata parser

enum SafeXMLReader {
    struct ElementValue {
        let localName: String
        let qualifiedName: String
        let value: String
    }

    struct CustomProperty {
        let name: String
        let value: String
    }

    struct ODTMeta {
        var elements: [ElementValue] = []
        var statistics: [String: String] = [:]
        var userDefined: [(name: String, value: String)] = []
    }

    static func parseSimpleElements(_ data: Data) -> [ElementValue] {
        let delegate = SimpleXMLDelegate()
        runParser(data: data, delegate: delegate)
        return delegate.results
    }

    static func parseDOCXCustomProperties(_ data: Data) -> [CustomProperty] {
        let delegate = DOCXCustomXMLDelegate()
        runParser(data: data, delegate: delegate)
        return delegate.results
    }

    static func parseODTMeta(_ data: Data) -> ODTMeta {
        let delegate = ODTMetaXMLDelegate()
        runParser(data: data, delegate: delegate)
        return delegate.result
    }

    /// Extracts flat key/value pairs from an XMP XML packet (used for PDF catalog `/Metadata`).
    static func parseXMPPacket(_ data: Data) -> [(key: String, value: String)] {
        let delegate = XMPPacketDelegate()
        runParser(data: data, delegate: delegate)
        return delegate.results
    }

    private static func runParser(data: Data, delegate: XMLParserDelegate) {
        guard data.count <= SafetyLimits.maxMetadataPayloadBytes else { return }
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = false
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = delegate
        _ = parser.parse()
    }

    private static func localName(of qualified: String) -> String {
        qualified.split(separator: ":").last.map(String.init) ?? qualified
    }

    private final class SimpleXMLDelegate: NSObject, XMLParserDelegate {
        var results: [ElementValue] = []
        private var currentName: String?
        private var buffer = ""

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
            currentName = elementName
            buffer = ""
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if currentName != nil, buffer.count < 8_192 { buffer += string }
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            if currentName == elementName {
                let trimmed = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    results.append(ElementValue(
                        localName: SafeXMLReader.localName(of: elementName),
                        qualifiedName: elementName,
                        value: trimmed
                    ))
                }
            }
            currentName = nil
            buffer = ""
        }
    }

    private final class DOCXCustomXMLDelegate: NSObject, XMLParserDelegate {
        var results: [CustomProperty] = []
        private var activePropName: String?
        private var insideValue = false
        private var buffer = ""

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
            let local = SafeXMLReader.localName(of: elementName)
            if local == "property", let name = attributeDict["name"], !name.isEmpty {
                activePropName = name
                insideValue = false
                buffer = ""
            } else if activePropName != nil {
                insideValue = true
                buffer = ""
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if insideValue, buffer.count < 8_192 { buffer += string }
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            let local = SafeXMLReader.localName(of: elementName)
            if local == "property" {
                activePropName = nil
                insideValue = false
                buffer = ""
            } else if insideValue, let name = activePropName {
                let trimmed = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    results.append(CustomProperty(name: name, value: trimmed))
                }
                insideValue = false
                buffer = ""
            }
        }
    }

    private final class ODTMetaXMLDelegate: NSObject, XMLParserDelegate {
        var result = ODTMeta()
        private var currentName: String?
        private var userDefinedName: String?
        private var buffer = ""

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
            let local = SafeXMLReader.localName(of: elementName)
            if local == "document-statistic" {
                for (k, v) in attributeDict where !v.isEmpty { result.statistics[k] = v }
                return
            }
            if local == "user-defined", let name = attributeDict["meta:name"], !name.isEmpty {
                userDefinedName = name
                buffer = ""
                return
            }
            currentName = elementName
            buffer = ""
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if (currentName != nil || userDefinedName != nil), buffer.count < 8_192 { buffer += string }
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            let local = SafeXMLReader.localName(of: elementName)
            let trimmed = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
            if local == "user-defined", let name = userDefinedName {
                if !trimmed.isEmpty { result.userDefined.append((name, trimmed)) }
                userDefinedName = nil
            } else if currentName == elementName, !trimmed.isEmpty {
                result.elements.append(ElementValue(localName: local, qualifiedName: elementName, value: trimmed))
                currentName = nil
            }
            buffer = ""
        }
    }

    private final class XMPPacketDelegate: NSObject, XMLParserDelegate {
        var results: [(key: String, value: String)] = []
        private var stack: [String] = []
        private var buffer = ""

        private static let ignoredElements: Set<String> = [
            "xmpmeta", "RDF", "Description", "Alt", "Bag", "Seq", "li",
        ]

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
            stack.append(elementName)
            buffer = ""
            // XMP often stores scalar properties as attributes on rdf:Description.
            if SafeXMLReader.localName(of: elementName) == "Description" {
                for (key, value) in attributeDict.sorted(by: { $0.key < $1.key }) {
                    guard !key.hasPrefix("xmlns"), key != "rdf:about", !value.isEmpty else { continue }
                    results.append((key, value))
                }
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if buffer.count < 8_192 { buffer += string }
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            let trimmed = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                // If inside rdf:li, attribute the text to the nearest semantic ancestor (e.g. dc:creator).
                let semantic = stack.reversed().first { !Self.ignoredElements.contains(SafeXMLReader.localName(of: $0)) }
                if let semantic {
                    results.append((semantic, trimmed))
                }
            }
            if !stack.isEmpty { stack.removeLast() }
            buffer = ""
        }
    }
}
