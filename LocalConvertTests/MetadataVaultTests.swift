import Compression
import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import Testing
import UniformTypeIdentifiers
@testable import LocalConvert

@Suite("Metadata Vault (backup & exact restore)")
struct MetadataVaultTests {
    // MARK: - Images

    @Test("JPEG backup → strip/edit → restore is bit-exact, restores GPS/EXIF and original Creation Date")
    func jpegExactMetadataAndCreationDateRoundTrip() async throws {
        let directory = try Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let originalURL = try Fixtures.write(
            Fixtures.gradientImage(width: 96, height: 64),
            as: .jpeg,
            to: directory.appending(path: "original.jpg"),
            properties: [
                kCGImageDestinationLossyCompressionQuality: 0.85,
                kCGImagePropertyTIFFDictionary: [
                    kCGImagePropertyTIFFMake: "Leica",
                    kCGImagePropertyTIFFModel: "Q3",
                    kCGImagePropertyTIFFArtist: "Elena Rostova",
                ],
                kCGImagePropertyExifDictionary: [
                    kCGImagePropertyExifUserComment: "Original capture note",
                    kCGImagePropertyExifDateTimeOriginal: "2024:03:15 09:30:00",
                ],
                kCGImagePropertyGPSDictionary: [
                    kCGImagePropertyGPSLatitude: 37.3349,
                    kCGImagePropertyGPSLatitudeRef: "N",
                    kCGImagePropertyGPSLongitude: 122.0090,
                    kCGImagePropertyGPSLongitudeRef: "W",
                ],
                kCGImagePropertyIPTCDictionary: [
                    kCGImagePropertyIPTCCity: "Cupertino",
                ],
            ]
        )

        // Set a known historical Creation Date on the original file.
        let originalCreationDate = Date(timeIntervalSince1970: 1_710_495_000) // 2024-03-15 09:30:00 UTC
        try FileManager.default.setAttributes([.creationDate: originalCreationDate], ofItemAtPath: originalURL.path)

        // 1. Capture and save .lcmeta backup in a separate folder.
        let backupFolder = directory.appending(path: "backups", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: backupFolder, withIntermediateDirectories: true)
        let backupURL = backupFolder.appending(path: "original.lcmeta")

        let captured = try await MetadataVaultService.capture(from: originalURL, includeFileDates: true)
        #expect(captured.kind == .image)
        #expect(captured.fileCreationDate != nil)
        try MetadataVaultService.save(captured, to: backupURL)

        // 2. Simulate external edit / metadata strip creating a fresh file with "now" creation date.
        let strippedOut = try await ImageConversionEngine().convert(
            Fixtures.request(originalURL, .jpeg, .jpeg, strip: true, output: directory)
        ) { _ in }
        let editedURL = strippedOut.url
        let strippedReport = await MetadataReaderService.read(from: editedURL)
        #expect(!strippedReport.entries.contains { $0.key == "GPS Coordinates" })

        // 3. Reload backup from disk and restore onto the edited JPEG.
        let loaded = try await MetadataVaultService.load(from: backupURL)
        let restoredURL = directory.appending(path: "restored.jpg")
        let result = try await MetadataVaultService.restore(
            loaded,
            onto: editedURL,
            to: restoredURL,
            options: MetadataRestoreOptions(preserveEditedOrientationAndDimensions: true, restoreFileCreationDate: true)
        )

        #expect(result.fidelity == .bitExact)
        #expect(result.verification == .pixelIdentical)
        #expect(result.creationDateRestored != nil)

        // Verify metadata tags were restored accurately.
        let restoredReport = await MetadataReaderService.read(from: restoredURL)
        #expect(restoredReport.entries.contains { $0.key == "GPS Coordinates" && $0.value.contains("37.334900") && $0.value.contains("-122.009000") })
        #expect(restoredReport.entries.contains { $0.key == "TIFF · Make" && $0.value == "Leica" })
        #expect(restoredReport.entries.contains { $0.key == "TIFF · Artist" && $0.value == "Elena Rostova" })
        #expect(restoredReport.entries.contains { $0.key == "EXIF · UserComment" && $0.value == "Original capture note" })

        // Verify filesystem Creation Date matches the original timestamp.
        let restoredAttrs = try FileManager.default.attributesOfItem(atPath: restoredURL.path)
        let restoredDate = try #require(restoredAttrs[.creationDate] as? Date)
        #expect(abs(restoredDate.timeIntervalSince(originalCreationDate)) < 2.0)
    }

    @Test("Restoring onto a cropped JPEG preserves edited dimensions and respects Creation Date toggle off")
    func jpegCroppedEditAndOptionalCreationDateOff() async throws {
        let directory = try Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let originalURL = try Fixtures.write(
            Fixtures.gradientImage(width: 100, height: 80),
            as: .jpeg,
            to: directory.appending(path: "wide.jpg"),
            properties: [
                kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "Sony"],
                kCGImagePropertyGPSDictionary: [
                    kCGImagePropertyGPSLatitude: 35.6762,
                    kCGImagePropertyGPSLatitudeRef: "N",
                    kCGImagePropertyGPSLongitude: 139.6503,
                    kCGImagePropertyGPSLongitudeRef: "E",
                ],
            ]
        )
        let historicalDate = Date(timeIntervalSince1970: 1_672_531_200) // 2023-01-01
        try FileManager.default.setAttributes([.creationDate: historicalDate], ofItemAtPath: originalURL.path)

        let backup = try await MetadataVaultService.capture(from: originalURL, includeFileDates: true)

        // Cropped edit (40x30) with no metadata.
        let croppedURL = try Fixtures.write(
            Fixtures.gradientImage(width: 40, height: 30),
            as: .jpeg,
            to: directory.appending(path: "cropped.jpg")
        )
        let restoredURL = directory.appending(path: "cropped-restored.jpg")

        let result = try await MetadataVaultService.restore(
            backup,
            onto: croppedURL,
            to: restoredURL,
            options: MetadataRestoreOptions(preserveEditedOrientationAndDimensions: true, restoreFileCreationDate: false)
        )

        #expect(result.fidelity == .bitExact)
        #expect(result.verification == .pixelIdentical)
        #expect(result.creationDateRestored == nil)

        let report = await MetadataReaderService.read(from: restoredURL)
        #expect(report.entries.contains { $0.key == "Dimensions" && $0.value == "40 × 30 px" })
        #expect(report.entries.contains { $0.key == "TIFF · Make" && $0.value == "Sony" })
        #expect(report.entries.contains { $0.key == "GPS Coordinates" && $0.value.contains("35.676200") })

        let restoredAttrs = try FileManager.default.attributesOfItem(atPath: restoredURL.path)
        let restoredDate = try #require(restoredAttrs[.creationDate] as? Date)
        #expect(abs(restoredDate.timeIntervalSince(historicalDate)) > 86_400)
    }

    @Test("PNG backup and restore preserves pixels losslessly and restores metadata")
    func pngMetadataRoundTrip() async throws {
        let directory = try Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let originalURL = try Fixtures.write(
            Fixtures.gradientImage(width: 64, height: 48),
            as: .png,
            to: directory.appending(path: "art.png"),
            properties: [
                kCGImagePropertyTIFFDictionary: [
                    kCGImagePropertyTIFFArtist: "Pixel Artist",
                    kCGImagePropertyTIFFSoftware: "StudioPro",
                ],
                kCGImagePropertyExifDictionary: [
                    kCGImagePropertyExifUserComment: "Lossless master",
                ],
            ]
        )
        let backup = try await MetadataVaultService.capture(from: originalURL, includeFileDates: false)
        #expect(backup.fileCreationDate == nil)

        // Fresh stripped PNG
        let editedURL = try Fixtures.write(
            Fixtures.gradientImage(width: 64, height: 48),
            as: .png,
            to: directory.appending(path: "art-edited.png")
        )
        let restoredURL = directory.appending(path: "art-restored.png")

        let result = try await MetadataVaultService.restore(
            backup,
            onto: editedURL,
            to: restoredURL,
            options: MetadataRestoreOptions(preserveEditedOrientationAndDimensions: true, restoreFileCreationDate: false)
        )

        #expect(result.fidelity.isLossless)
        #expect(result.verification == .pixelIdentical)
        let report = await MetadataReaderService.read(from: restoredURL)
        #expect(report.entries.contains { $0.value.contains("Pixel Artist") })
        #expect(report.entries.contains { $0.value.contains("Lossless master") })
    }

    // MARK: - PDF

    @Test("PDF backup and restore recovers exact Document Info attributes")
    func pdfMetadataRoundTrip() async throws {
        let directory = try Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let originalPDF = directory.appending(path: "contract.pdf")
        try writeSimplePDF(to: originalPDF, info: [
            kCGPDFContextTitle: "Master Agreement",
            kCGPDFContextAuthor: "Legal Team",
            kCGPDFContextSubject: "Vendor Terms",
            kCGPDFContextCreator: "DocStudio",
            kCGPDFContextKeywords: "nda, master",
        ])

        let backup = try await MetadataVaultService.capture(from: originalPDF, includeFileDates: true)
        #expect(backup.kind == .pdf)

        // Edited PDF with blank metadata
        let editedPDF = directory.appending(path: "contract-edited.pdf")
        try writeSimplePDF(to: editedPDF, info: [:])

        let restoredPDF = directory.appending(path: "contract-restored.pdf")
        let result = try await MetadataVaultService.restore(
            backup,
            onto: editedPDF,
            to: restoredPDF,
            options: MetadataRestoreOptions(preserveEditedOrientationAndDimensions: true, restoreFileCreationDate: true)
        )
        #expect(result.fidelity == .lossless)

        let report = await MetadataReaderService.read(from: restoredPDF)
        #expect(report.entries.contains { $0.key == "Title" && $0.value == "Master Agreement" })
        #expect(report.entries.contains { $0.key == "Author" && $0.value == "Legal Team" })
        #expect(report.entries.contains { $0.key == "Subject" && $0.value == "Vendor Terms" })
        #expect(report.entries.contains { $0.key == "Creator Application" && $0.value == "DocStudio" })
    }

    // MARK: - Word (.docx) & OpenDocument (.odt)

    @Test("Word (.docx) metadata restore puts original XML back while keeping edited document body byte-identical")
    func docxMetadataRoundTripPreservesBody() async throws {
        let directory = try Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let originalCore = """
        <?xml version="1.0" encoding="UTF-8"?>
        <cp:coreProperties xmlns:cp="http://schemas.openxmlformats.org/package/2006/metadata/core-properties"
                           xmlns:dc="http://purl.org/dc/elements/1.1/">
          <dc:title>Board Deck</dc:title>
          <dc:creator>Original Author</dc:creator>
          <cp:lastModifiedBy>CFO</cp:lastModifiedBy>
        </cp:coreProperties>
        """
        let originalApp = """
        <?xml version="1.0" encoding="UTF-8"?>
        <Properties xmlns="http://schemas.openxmlformats.org/officeDocument/2006/extended-properties">
          <Company>Acme Holdings</Company>
          <Pages>9</Pages>
        </Properties>
        """
        let originalBody = Data("<w:document><w:body><w:p>Original Draft</w:p></w:body></w:document>".utf8)
        let originalURL = directory.appending(path: "deck.docx")
        try VaultZipFixture.write([
            ("word/document.xml", originalBody, true),
            ("docProps/core.xml", Data(originalCore.utf8), true),
            ("docProps/app.xml", Data(originalApp.utf8), false),
        ], to: originalURL)

        let backup = try await MetadataVaultService.capture(from: originalURL, includeFileDates: true)
        #expect(backup.kind == .docx)

        // Simulate user editing the Word document body while an editor strips/overwrites docProps.
        let editedBody = Data("<w:document><w:body><w:p>EDITED FINAL TEXT v2</w:p></w:body></w:document>".utf8)
        let wipedCore = Data("<?xml version=\"1.0\"?><cp:coreProperties xmlns:cp=\"http://schemas.openxmlformats.org/package/2006/metadata/core-properties\"/>".utf8)
        let editedURL = directory.appending(path: "deck-edited.docx")
        try VaultZipFixture.write([
            ("word/document.xml", editedBody, true),
            ("docProps/core.xml", wipedCore, true),
        ], to: editedURL)

        let restoredURL = directory.appending(path: "deck-restored.docx")
        let result = try await MetadataVaultService.restore(
            backup,
            onto: editedURL,
            to: restoredURL,
            options: MetadataRestoreOptions(preserveEditedOrientationAndDimensions: true, restoreFileCreationDate: true)
        )
        #expect(result.fidelity == .bitExact)

        // Verify metadata is restored...
        let report = await MetadataReaderService.read(from: restoredURL)
        #expect(report.entries.contains { $0.key == "Title" && $0.value == "Board Deck" })
        #expect(report.entries.contains { $0.key == "Author" && $0.value == "Original Author" })
        #expect(report.entries.contains { $0.key == "Last Modified By" && $0.value == "CFO" })
        #expect(report.entries.contains { $0.key == "Company" && $0.value == "Acme Holdings" })

        // ...AND the edited body inside word/document.xml is untouched byte-for-byte!
        let extractedBody = SafeZipReader.extractEntries(from: restoredURL, matching: ["word/document.xml"]).files["word/document.xml"]
        #expect(extractedBody == editedBody)
    }

    @Test("OpenDocument (.odt) metadata restore preserves content.xml and restores meta.xml")
    func odtMetadataRoundTrip() async throws {
        let directory = try Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let metaXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <office:document-meta xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0"
                              xmlns:dc="http://purl.org/dc/elements/1.1/"
                              xmlns:meta="urn:oasis:names:tc:opendocument:xmlns:meta:1.0">
          <office:meta>
            <dc:title>Research Notes</dc:title>
            <meta:initial-creator>Dr. Vega</meta:initial-creator>
          </office:meta>
        </office:document-meta>
        """
        let origURL = directory.appending(path: "notes.odt")
        try VaultZipFixture.write([
            ("content.xml", Data("<office:body>v1</office:body>".utf8), true),
            ("meta.xml", Data(metaXML.utf8), true),
        ], to: origURL)

        let backup = try await MetadataVaultService.capture(from: origURL, includeFileDates: false)

        let editedContent = Data("<office:body>v2 edited</office:body>".utf8)
        let editedURL = directory.appending(path: "notes-edited.odt")
        try VaultZipFixture.write([("content.xml", editedContent, true)], to: editedURL)

        let restoredURL = directory.appending(path: "notes-restored.odt")
        _ = try await MetadataVaultService.restore(backup, onto: editedURL, to: restoredURL, options: .init())

        let report = await MetadataReaderService.read(from: restoredURL)
        #expect(report.entries.contains { $0.key == "Title" && $0.value == "Research Notes" })
        #expect(report.entries.contains { $0.key == "Initial Creator" && $0.value == "Dr. Vega" })
        let content = SafeZipReader.extractEntries(from: restoredURL, matching: ["content.xml"]).files["content.xml"]
        #expect(content == editedContent)
    }

    // MARK: - Lossless Strip Metadata (Metadata section, zero compression)

    @Test("Metadata section Strip Metadata removes JPEG EXIF/GPS bit-exact without re-compressing")
    func stripJPEGZeroCompression() async throws {
        let directory = try Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let sourceURL = try Fixtures.write(
            Fixtures.gradientImage(width: 96, height: 64),
            as: .jpeg,
            to: directory.appending(path: "photo.jpg"),
            properties: [
                kCGImageDestinationLossyCompressionQuality: 0.85,
                kCGImagePropertyTIFFDictionary: [
                    kCGImagePropertyTIFFMake: "Canon",
                    kCGImagePropertyTIFFArtist: "Private Name",
                ],
                kCGImagePropertyExifDictionary: [kCGImagePropertyExifUserComment: "Personal"],
                kCGImagePropertyGPSDictionary: [
                    kCGImagePropertyGPSLatitude: 37.3349,
                    kCGImagePropertyGPSLatitudeRef: "N",
                    kCGImagePropertyGPSLongitude: 122.0090,
                    kCGImagePropertyGPSLongitudeRef: "W",
                ],
            ]
        )

        let cleanedURL = directory.appending(path: "photo-clean.jpg")
        let result = try await MetadataVaultService.stripMetadata(from: sourceURL, to: cleanedURL)

        #expect(result.fidelity == .bitExact)
        #expect(result.verification == .pixelIdentical)

        let report = await MetadataReaderService.read(from: cleanedURL)
        #expect(!report.entries.contains { $0.key == "GPS Coordinates" })
        #expect(!report.entries.contains { $0.value.contains("Private Name") })
        #expect(!report.entries.contains { $0.value.contains("Personal") })
    }

    @Test("Metadata section Strip Metadata removes PNG metadata losslessly with identical pixels")
    func stripPNGZeroCompression() async throws {
        let directory = try Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let sourceURL = try Fixtures.write(
            Fixtures.gradientImage(width: 64, height: 48),
            as: .png,
            to: directory.appending(path: "graphic.png"),
            properties: [
                kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFArtist: "Hidden Author"],
                kCGImagePropertyExifDictionary: [kCGImagePropertyExifUserComment: "Hidden Comment"],
            ]
        )

        let cleanedURL = directory.appending(path: "graphic-clean.png")
        let result = try await MetadataVaultService.stripMetadata(from: sourceURL, to: cleanedURL)

        #expect(result.fidelity == .lossless)
        #expect(result.verification == .pixelIdentical)

        let report = await MetadataReaderService.read(from: cleanedURL)
        #expect(!report.entries.contains { $0.value.contains("Hidden Author") })
        #expect(!report.entries.contains { $0.value.contains("Hidden Comment") })
    }

    @Test("Metadata section Strip Metadata cleans PDF Info and embedded JPEG GPS without compressing images")
    func stripPDFZeroCompression() async throws {
        let directory = try Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let jpegURL = try Fixtures.write(
            Fixtures.gradientImage(width: 80, height: 60),
            as: .jpeg,
            to: directory.appending(path: "embedded.jpg"),
            properties: [
                kCGImageDestinationLossyCompressionQuality: 0.9,
                kCGImagePropertyGPSDictionary: [
                    kCGImagePropertyGPSLatitude: 51.5074,
                    kCGImagePropertyGPSLatitudeRef: "N",
                    kCGImagePropertyGPSLongitude: 0.1278,
                    kCGImagePropertyGPSLongitudeRef: "W",
                ],
            ]
        )

        let pdfURL = directory.appending(path: "secret.pdf")
        var box = CGRect(x: 0, y: 0, width: 200, height: 150)
        let info: [CFString: Any] = [
            kCGPDFContextTitle: "Confidential",
            kCGPDFContextAuthor: "Secret Author",
            kCGPDFContextCreator: "PrivateApp",
        ]
        let consumer = try #require(CGDataConsumer(url: pdfURL as CFURL))
        let context = try #require(CGContext(consumer: consumer, mediaBox: &box, info as CFDictionary))
        let provider = try #require(CGDataProvider(url: jpegURL as CFURL))
        let image = try #require(CGImage(jpegDataProviderSource: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent))
        context.beginPage(mediaBox: &box)
        context.draw(image, in: box)
        context.endPage()
        context.closePDF()

        let cleanedPDF = directory.appending(path: "secret-clean.pdf")
        let result = try await MetadataVaultService.stripMetadata(from: pdfURL, to: cleanedPDF)
        #expect(result.fidelity == .lossless)

        let report = await MetadataReaderService.read(from: cleanedPDF)
        #expect(!report.entries.contains { $0.key == "Title" })
        #expect(!report.entries.contains { $0.key == "Author" })
        #expect(!report.entries.contains { $0.key == "Embedded Images with Metadata" })

        // Extract the embedded JPEG from the cleaned PDF and confirm zero quality loss (pixel-identical!).
        let extracted = try await PDFConversionEngine().convert(
            Fixtures.request(cleanedPDF, .pdf, .pdfImages, output: directory)
        ) { _ in }
        let files = try FileManager.default.contentsOfDirectory(at: extracted.url, includingPropertiesForKeys: nil)
        let extractedJPEG = try #require(files.first { $0.pathExtension == "jpg" })
        #expect(PixelVerifier.compare(original: jpegURL, converted: extractedJPEG) == .pixelIdentical)
    }

    @Test("Metadata section Strip Metadata cleans Word (.docx) and ODT metadata while keeping body bytes untouched")
    func stripDocxAndODTBitExact() async throws {
        let directory = try Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let body = Data("<w:document><w:body><w:p>Exact Intact Body</w:p></w:body></w:document>".utf8)
        let core = Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <cp:coreProperties xmlns:cp="http://schemas.openxmlformats.org/package/2006/metadata/core-properties"
                           xmlns:dc="http://purl.org/dc/elements/1.1/">
          <dc:title>Internal Plan</dc:title>
          <dc:creator>CEO</dc:creator>
        </cp:coreProperties>
        """.utf8)
        let app = Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <Properties xmlns="http://schemas.openxmlformats.org/officeDocument/2006/extended-properties">
          <Company>Secret Corp</Company>
        </Properties>
        """.utf8)
        let docxURL = directory.appending(path: "plan.docx")
        try VaultZipFixture.write([
            ("word/document.xml", body, true),
            ("docProps/core.xml", core, true),
            ("docProps/app.xml", app, true),
        ], to: docxURL)

        let cleanedDocx = directory.appending(path: "plan-clean.docx")
        let result = try await MetadataVaultService.stripMetadata(from: docxURL, to: cleanedDocx)
        #expect(result.fidelity == .bitExact)

        let report = await MetadataReaderService.read(from: cleanedDocx)
        #expect(!report.entries.contains { $0.key == "Author" })
        #expect(!report.entries.contains { $0.key == "Company" })
        #expect(!report.entries.contains { $0.key == "Title" })
        let intactBody = SafeZipReader.extractEntries(from: cleanedDocx, matching: ["word/document.xml"]).files["word/document.xml"]
        #expect(intactBody == body)

        // ODT check
        let odtContent = Data("<office:body>ODT Intact</office:body>".utf8)
        let odtMeta = Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <office:document-meta xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0"
                              xmlns:dc="http://purl.org/dc/elements/1.1/"
                              xmlns:meta="urn:oasis:names:tc:opendocument:xmlns:meta:1.0">
          <office:meta><dc:title>Private ODT</dc:title><meta:initial-creator>Secret</meta:initial-creator></office:meta>
        </office:document-meta>
        """.utf8)
        let odtURL = directory.appending(path: "note.odt")
        try VaultZipFixture.write([("content.xml", odtContent, true), ("meta.xml", odtMeta, true)], to: odtURL)

        let cleanedODT = directory.appending(path: "note-clean.odt")
        let odtResult = try await MetadataVaultService.stripMetadata(from: odtURL, to: cleanedODT)
        #expect(odtResult.fidelity == .bitExact)
        let odtReport = await MetadataReaderService.read(from: cleanedODT)
        #expect(!odtReport.entries.contains { $0.key == "Title" })
        #expect(!odtReport.entries.contains { $0.key == "Initial Creator" })
        let intactODT = SafeZipReader.extractEntries(from: cleanedODT, matching: ["content.xml"]).files["content.xml"]
        #expect(intactODT == odtContent)
    }

    // MARK: - Security & validation

    @Test("Rejects cross-kind restore (image backup onto PDF), corrupt backup, and oversized backup")
    func securityValidations() async throws {
        let directory = try Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        // 1. Cross-kind rejection
        let imgURL = try Fixtures.write(Fixtures.gradientImage(), as: .jpeg, to: directory.appending(path: "pic.jpg"))
        let pdfURL = directory.appending(path: "doc.pdf")
        try writeSimplePDF(to: pdfURL, info: [:])
        let imageBackup = try await MetadataVaultService.capture(from: imgURL, includeFileDates: false)

        await #expect(throws: MetadataVaultError.self) {
            _ = try await MetadataVaultService.restore(
                imageBackup,
                onto: pdfURL,
                to: directory.appending(path: "out.pdf"),
                options: .init()
            )
        }

        // 2. Corrupt JSON backup
        let corruptURL = directory.appending(path: "bad.lcmeta")
        try Data("{ not valid json".utf8).write(to: corruptURL)
        await #expect(throws: MetadataVaultError.self) {
            _ = try await MetadataVaultService.load(from: corruptURL)
        }

        // 3. Oversized backup (> 16 MB) rejected before reading
        let hugeURL = directory.appending(path: "huge.lcmeta")
        FileManager.default.createFile(atPath: hugeURL.path, contents: nil)
        let fh = try FileHandle(forWritingTo: hugeURL)
        try fh.truncate(atOffset: UInt64(SafetyLimits.maxMetadataBackupBytes + 1024))
        try fh.close()
        await #expect(throws: MetadataVaultError.self) {
            _ = try await MetadataVaultService.load(from: hugeURL)
        }
    }

    // MARK: - Helpers

    private func writeSimplePDF(to url: URL, info: [CFString: Any]) throws {
        var box = CGRect(x: 0, y: 0, width: 200, height: 200)
        let consumer = try #require(CGDataConsumer(url: url as CFURL))
        let context = try #require(CGContext(consumer: consumer, mediaBox: &box, info as CFDictionary))
        context.beginPage(mediaBox: &box)
        context.setFillColor(gray: 0.9, alpha: 1)
        context.fill(box)
        context.endPage()
        context.closePDF()
    }
}

private enum VaultZipFixture {
    static func write(_ entries: [(name: String, data: Data, deflate: Bool)], to url: URL) throws {
        var archive = Data()
        var cd = Data()

        for entry in entries {
            let nameData = Data(entry.name.utf8)
            let method: UInt16 = entry.deflate ? 8 : 0
            let payload = entry.deflate ? deflateRaw(entry.data) : entry.data
            let crc = SafeZipRewriter.computeCRC32(entry.data)
            let localOffset = UInt32(archive.count)

            appendUInt32(&archive, 0x0403_4B50)
            appendUInt16(&archive, 20)
            appendUInt16(&archive, 0x0800)
            appendUInt16(&archive, method)
            appendUInt16(&archive, 0)
            appendUInt16(&archive, 0)
            appendUInt32(&archive, crc)
            appendUInt32(&archive, UInt32(payload.count))
            appendUInt32(&archive, UInt32(entry.data.count))
            appendUInt16(&archive, UInt16(nameData.count))
            appendUInt16(&archive, 0)
            archive.append(nameData)
            archive.append(payload)

            appendUInt32(&cd, 0x0201_4B50)
            appendUInt16(&cd, 20)
            appendUInt16(&cd, 20)
            appendUInt16(&cd, 0x0800)
            appendUInt16(&cd, method)
            appendUInt16(&cd, 0)
            appendUInt16(&cd, 0)
            appendUInt32(&cd, crc)
            appendUInt32(&cd, UInt32(payload.count))
            appendUInt32(&cd, UInt32(entry.data.count))
            appendUInt16(&cd, UInt16(nameData.count))
            appendUInt16(&cd, 0)
            appendUInt16(&cd, 0)
            appendUInt16(&cd, 0)
            appendUInt16(&cd, 0)
            appendUInt32(&cd, 0)
            appendUInt32(&cd, localOffset)
            cd.append(nameData)
        }

        let cdOffset = UInt32(archive.count)
        let cdSize = UInt32(cd.count)
        archive.append(cd)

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

    private static func deflateRaw(_ input: Data) -> Data {
        let capacity = max(input.count + 64, 128)
        var output = Data(count: capacity)
        let count: Int = input.withUnsafeBytes { src in
            output.withUnsafeMutableBytes { dst in
                guard let s = src.bindMemory(to: UInt8.self).baseAddress,
                      let d = dst.bindMemory(to: UInt8.self).baseAddress
                else { return 0 }
                return compression_encode_buffer(d, capacity, s, input.count, nil, COMPRESSION_ZLIB)
            }
        }
        if count > 0 { output.count = count; return output }
        return input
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
