import Compression
import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import LocalConvert

@Suite("Metadata inspector (V1 read-only)")
struct MetadataReaderTests {
    // MARK: - Images

    @Test("Reads EXIF, GPS, TIFF, and IPTC metadata from JPEG and flags privacy tags")
    func imageMetadataReading() async throws {
        let directory = try Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let url = try Fixtures.write(
            Fixtures.gradientImage(width: 80, height: 60),
            as: .jpeg,
            to: directory.appending(path: "holiday.jpg"),
            properties: [
                kCGImagePropertyTIFFDictionary: [
                    kCGImagePropertyTIFFMake: "Fujifilm",
                    kCGImagePropertyTIFFModel: "X-T5",
                    kCGImagePropertyTIFFArtist: "Jane Doe",
                ],
                kCGImagePropertyExifDictionary: [
                    kCGImagePropertyExifUserComment: "Secret note",
                    kCGImagePropertyExifDateTimeOriginal: "2026:08:15 14:30:00",
                ],
                kCGImagePropertyGPSDictionary: [
                    kCGImagePropertyGPSLatitude: 37.3349,
                    kCGImagePropertyGPSLatitudeRef: "N",
                    kCGImagePropertyGPSLongitude: 122.0090,
                    kCGImagePropertyGPSLongitudeRef: "W",
                ],
                kCGImagePropertyIPTCDictionary: [
                    kCGImagePropertyIPTCCity: "Cupertino",
                    kCGImagePropertyIPTCByline: ["Jane Doe"],
                ],
            ]
        )

        let report = await MetadataReaderService.read(from: url)

        #expect(report.fileName == "holiday.jpg")
        #expect(report.byteCount > 0)
        #expect(report.entries.contains { $0.key == "Dimensions" && $0.value == "80 × 60 px" })
        #expect(report.entries.contains { $0.key == "GPS Coordinates" && $0.value.contains("37.334900") && $0.value.contains("-122.009000") && $0.isPrivacySensitive })
        #expect(report.entries.contains { $0.key == "TIFF · Make" && $0.value == "Fujifilm" })
        #expect(report.entries.contains { $0.key == "EXIF · UserComment" && $0.value == "Secret note" && $0.isPrivacySensitive })
        #expect(report.entries.contains { $0.key == "IPTC · City" && $0.value == "Cupertino" && $0.isPrivacySensitive })
        #expect(!report.privacyEntries.isEmpty)

        // Filtering & JSON export (ImageIO mirrors IPTC City into XMP photoshop:City as well)
        let filtered = report.filteredEntries(category: .privacy, searchText: "cupertino")
        #expect(!filtered.isEmpty)
        #expect(filtered.allSatisfy { $0.value == "Cupertino" && $0.isPrivacySensitive })
        #expect(report.exportJSON().contains("Fujifilm"))
    }

    // MARK: - PDF

    @Test("Reads PDF Info dictionary and flags embedded JPEG with GPS")
    func pdfMetadataReading() async throws {
        let directory = try Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let jpegURL = try Fixtures.write(
            Fixtures.gradientImage(width: 64, height: 64),
            as: .jpeg,
            to: directory.appending(path: "embedded.jpg"),
            properties: [
                kCGImagePropertyGPSDictionary: [
                    kCGImagePropertyGPSLatitude: 48.8566,
                    kCGImagePropertyGPSLatitudeRef: "N",
                    kCGImagePropertyGPSLongitude: 2.3522,
                    kCGImagePropertyGPSLongitudeRef: "E",
                ],
            ]
        )

        let pdfURL = directory.appending(path: "report.pdf")
        var box = CGRect(x: 0, y: 0, width: 200, height: 200)
        let info: [CFString: Any] = [
            kCGPDFContextTitle: "Quarterly Report",
            kCGPDFContextAuthor: "Alice Smith",
            kCGPDFContextSubject: "Finance",
            kCGPDFContextCreator: "CustomTool",
            kCGPDFContextKeywords: "q4, audit",
        ]
        let consumer = try #require(CGDataConsumer(url: pdfURL as CFURL))
        let context = try #require(CGContext(consumer: consumer, mediaBox: &box, info as CFDictionary))
        let provider = try #require(CGDataProvider(url: jpegURL as CFURL))
        let image = try #require(CGImage(jpegDataProviderSource: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent))
        context.beginPage(mediaBox: &box)
        context.draw(image, in: box)
        context.endPage()
        context.closePDF()

        let report = await MetadataReaderService.read(from: pdfURL)

        #expect(report.kindLabel == "PDF Document")
        #expect(report.entries.contains { $0.key == "Title" && $0.value == "Quarterly Report" })
        #expect(report.entries.contains { $0.key == "Author" && $0.value == "Alice Smith" && $0.isPrivacySensitive })
        #expect(report.entries.contains { $0.key == "Subject" && $0.value == "Finance" })
        #expect(report.entries.contains { $0.key == "Creator Application" && $0.value == "CustomTool" })
        #expect(report.entries.contains { $0.key == "Pages" && $0.value == "1" })
        #expect(report.entries.contains { $0.key == "Embedded Images with Metadata" && $0.isPrivacySensitive })
    }

    // MARK: - Word (.docx)

    @Test("Reads Word (.docx) core, app, and custom XML metadata from Deflate and Stored ZIP entries")
    func docxMetadataReading() async throws {
        let directory = try Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let coreXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <cp:coreProperties xmlns:cp="http://schemas.openxmlformats.org/package/2006/metadata/core-properties"
                           xmlns:dc="http://purl.org/dc/elements/1.1/"
                           xmlns:dcterms="http://purl.org/dc/terms/">
          <dc:title>Project Proposal</dc:title>
          <dc:subject>Architecture</dc:subject>
          <dc:creator>John Appleseed</dc:creator>
          <cp:lastModifiedBy>Grace Hopper</cp:lastModifiedBy>
          <cp:keywords>swift, macos</cp:keywords>
          <cp:revision>7</cp:revision>
          <dcterms:created>2026-05-01T10:00:00Z</dcterms:created>
        </cp:coreProperties>
        """
        let appXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Properties xmlns="http://schemas.openxmlformats.org/officeDocument/2006/extended-properties">
          <Application>Microsoft Macintosh Word</Application>
          <AppVersion>16.0000</AppVersion>
          <Company>Acme Corp</Company>
          <Manager>Ada Lovelace</Manager>
          <Pages>12</Pages>
          <Words>3450</Words>
          <TotalTime>42</TotalTime>
        </Properties>
        """
        let customXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Properties xmlns="http://schemas.openxmlformats.org/officeDocument/2006/custom-properties"
                    xmlns:vt="http://schemas.openxmlformats.org/officeDocument/2006/docPropsVTypes">
          <property fmtid="{D5CDD505-2E9C-101B-9397-08002B2CF9AE}" pid="2" name="Classification">
            <vt:lpwstr>Confidential</vt:lpwstr>
          </property>
        </Properties>
        """

        let docxURL = directory.appending(path: "proposal.docx")
        try ZipBuilder.write([
            ("docProps/core.xml", Data(coreXML.utf8), true),    // Deflate
            ("docProps/app.xml", Data(appXML.utf8), false),     // Stored
            ("docProps/custom.xml", Data(customXML.utf8), true), // Deflate
        ], to: docxURL)

        let report = await MetadataReaderService.read(from: docxURL)

        #expect(report.kindLabel.contains("Word"))
        #expect(report.entries.contains { $0.key == "Title" && $0.value == "Project Proposal" })
        #expect(report.entries.contains { $0.key == "Author" && $0.value == "John Appleseed" && $0.isPrivacySensitive })
        #expect(report.entries.contains { $0.key == "Last Modified By" && $0.value == "Grace Hopper" && $0.isPrivacySensitive })
        #expect(report.entries.contains { $0.key == "Company" && $0.value == "Acme Corp" && $0.isPrivacySensitive })
        #expect(report.entries.contains { $0.key == "Manager" && $0.value == "Ada Lovelace" && $0.isPrivacySensitive })
        #expect(report.entries.contains { $0.key == "Pages" && $0.value == "12" })
        #expect(report.entries.contains { $0.key == "Words" && $0.value == "3450" })
        #expect(report.entries.contains { $0.key == "Revision" && $0.value == "7" })
        #expect(report.entries.contains { $0.key == "Classification" && $0.value == "Confidential" })
    }

    // MARK: - OpenDocument (.odt) & Rich Text (.rtf) & Text

    @Test("Reads OpenDocument (.odt) meta.xml statistics and properties")
    func odtMetadataReading() async throws {
        let directory = try Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let metaXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <office:document-meta xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0"
                              xmlns:dc="http://purl.org/dc/elements/1.1/"
                              xmlns:meta="urn:oasis:names:tc:opendocument:xmlns:meta:1.0">
          <office:meta>
            <dc:title>Open Spec</dc:title>
            <meta:initial-creator>Linus</meta:initial-creator>
            <meta:generator>LibreOffice/25.2</meta:generator>
            <meta:document-statistic meta:page-count="4" meta:word-count="900"/>
            <meta:user-defined meta:name="Department">Engineering</meta:user-defined>
          </office:meta>
        </office:document-meta>
        """
        let odtURL = directory.appending(path: "spec.odt")
        try ZipBuilder.write([("meta.xml", Data(metaXML.utf8), true)], to: odtURL)

        let report = await MetadataReaderService.read(from: odtURL)

        #expect(report.entries.contains { $0.key == "Title" && $0.value == "Open Spec" })
        #expect(report.entries.contains { $0.key == "Initial Creator" && $0.value == "Linus" && $0.isPrivacySensitive })
        #expect(report.entries.contains { $0.key == "Generator" && $0.value == "LibreOffice/25.2" })
        #expect(report.entries.contains { $0.key == "Page Count" && $0.value == "4" })
        #expect(report.entries.contains { $0.key == "Department" && $0.value == "Engineering" })
    }

    @Test("Reads Rich Text (.rtf) document info metadata")
    func rtfMetadataReading() async throws {
        let directory = try Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let rtf = """
        {\\rtf1\\ansi\\deff0
        {\\info{\\title Design Memo}{\\author Samira Khan}{\\subject Specs}{\\company Beta Labs}}
        Hello world from LocalConvert RTF test.
        }
        """
        let rtfURL = directory.appending(path: "memo.rtf")
        try Data(rtf.utf8).write(to: rtfURL)

        let report = await MetadataReaderService.read(from: rtfURL)

        #expect(report.entries.contains { $0.key == "Title" && $0.value == "Design Memo" })
        #expect(report.entries.contains { $0.key == "Author" && $0.value == "Samira Khan" && $0.isPrivacySensitive })
        #expect(report.entries.contains { $0.key == "Subject" && $0.value == "Specs" })
        #expect(report.entries.contains { $0.key == "Company" && $0.value == "Beta Labs" && $0.isPrivacySensitive })
    }

    // MARK: - Security tests (XXE, ZIP bombs, corrupt archives)

    @Test("XML parser blocks XXE external entity expansion in .docx metadata")
    func xmlBlocksXXE() async throws {
        let directory = try Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let secretFile = directory.appending(path: "secret.txt")
        try Data("TOP_SECRET_CANARY_12345".utf8).write(to: secretFile)

        let xxeXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE foo [ <!ENTITY xxe SYSTEM "\(secretFile.absoluteString)"> ]>
        <cp:coreProperties xmlns:cp="http://schemas.openxmlformats.org/package/2006/metadata/core-properties"
                           xmlns:dc="http://purl.org/dc/elements/1.1/">
          <dc:title>&xxe;</dc:title>
          <dc:creator>SafeAuthor</dc:creator>
        </cp:coreProperties>
        """
        let docxURL = directory.appending(path: "xxe.docx")
        try ZipBuilder.write([("docProps/core.xml", Data(xxeXML.utf8), false)], to: docxURL)

        let report = await MetadataReaderService.read(from: docxURL)
        #expect(!report.entries.contains { $0.value.contains("TOP_SECRET_CANARY_12345") })
    }

    @Test("ZIP reader rejects entries declaring uncompressed sizes past SafetyLimits without allocating")
    func zipBombHeaderRejected() async throws {
        let directory = try Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let docxURL = directory.appending(path: "bomb.docx")
        try ZipBuilder.write(
            [("docProps/core.xml", Data("<dc:title>Hi</dc:title>".utf8), false)],
            overrideUncompressedSize: UInt32(SafetyLimits.maxMetadataPayloadBytes + 500_000),
            to: docxURL
        )

        let report = await MetadataReaderService.read(from: docxURL)
        #expect(report.warnings.contains { $0.contains("safety limit") })
        #expect(!report.entries.contains { $0.key == "Title" })
    }

    @Test("Corrupt .docx file returns safely with a warning")
    func corruptDocxHandledGracefully() async throws {
        let directory = try Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let badURL = directory.appending(path: "corrupt.docx")
        try Data("not a zip archive at all".utf8).write(to: badURL)

        let report = await MetadataReaderService.read(from: badURL)
        #expect(!report.warnings.isEmpty)
    }
}

// MARK: - Minimal deterministic ZIP writer for test fixtures

private enum ZipBuilder {
    static func write(
        _ entries: [(name: String, data: Data, deflate: Bool)],
        overrideUncompressedSize: UInt32? = nil,
        to url: URL
    ) throws {
        var archive = Data()
        var centralDirectory = Data()

        for entry in entries {
            let nameData = Data(entry.name.utf8)
            let method: UInt16 = entry.deflate ? 8 : 0
            let payload = entry.deflate ? try deflateRaw(entry.data) : entry.data
            let localOffset = UInt32(archive.count)
            let compSize = UInt32(payload.count)
            let uncompSize = overrideUncompressedSize ?? UInt32(entry.data.count)

            // Local file header
            appendUInt32(&archive, 0x0403_4B50)
            appendUInt16(&archive, 20)
            appendUInt16(&archive, 0)
            appendUInt16(&archive, method)
            appendUInt16(&archive, 0)
            appendUInt16(&archive, 0)
            appendUInt32(&archive, 0) // CRC unused by our reader
            appendUInt32(&archive, compSize)
            appendUInt32(&archive, uncompSize)
            appendUInt16(&archive, UInt16(nameData.count))
            appendUInt16(&archive, 0)
            archive.append(nameData)
            archive.append(payload)

            // Central directory header
            appendUInt32(&centralDirectory, 0x0201_4B50)
            appendUInt16(&centralDirectory, 20)
            appendUInt16(&centralDirectory, 20)
            appendUInt16(&centralDirectory, 0)
            appendUInt16(&centralDirectory, method)
            appendUInt16(&centralDirectory, 0)
            appendUInt16(&centralDirectory, 0)
            appendUInt32(&centralDirectory, 0)
            appendUInt32(&centralDirectory, compSize)
            appendUInt32(&centralDirectory, uncompSize)
            appendUInt16(&centralDirectory, UInt16(nameData.count))
            appendUInt16(&centralDirectory, 0)
            appendUInt16(&centralDirectory, 0)
            appendUInt16(&centralDirectory, 0)
            appendUInt16(&centralDirectory, 0)
            appendUInt32(&centralDirectory, 0)
            appendUInt32(&centralDirectory, localOffset)
            centralDirectory.append(nameData)
        }

        let cdOffset = UInt32(archive.count)
        let cdSize = UInt32(centralDirectory.count)
        archive.append(centralDirectory)

        // End of Central Directory (EOCD)
        appendUInt32(&archive, 0x0605_4B50)
        appendUInt16(&archive, 0)
        appendUInt16(&archive, 0)
        appendUInt16(&archive, UInt16(entries.count))
        appendUInt16(&archive, UInt16(entries.count))
        appendUInt32(&archive, cdSize)
        appendUInt32(&archive, cdOffset)
        appendUInt16(&archive, 0)

        try archive.write(to: url, options: .atomic)
    }

    private static func deflateRaw(_ input: Data) throws -> Data {
        let capacity = max(input.count + 64, 128)
        var output = Data(count: capacity)
        let encodedCount: Int = input.withUnsafeBytes { src in
            output.withUnsafeMutableBytes { dst in
                guard let srcBase = src.bindMemory(to: UInt8.self).baseAddress,
                      let dstBase = dst.bindMemory(to: UInt8.self).baseAddress
                else { return 0 }
                return compression_encode_buffer(dstBase, capacity, srcBase, input.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard encodedCount > 0 else { throw ConversionError.writeFailed("deflate fixture failed") }
        output.count = encodedCount
        return output
    }

    private static func appendUInt16(_ data: inout Data, _ value: UInt16) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func appendUInt32(_ data: inout Data, _ value: UInt32) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }
}
