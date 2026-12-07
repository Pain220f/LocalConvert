import Compression
import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers

/// Captures exact, restorable metadata backups (`.lcmeta`) and restores them losslessly onto
/// edited files — including optional restoration of the original filesystem Creation Date.
///
/// Zero third-party dependencies, 100% on-device, and strictly within the existing App Sandbox.
enum MetadataVaultService {
    /// Determines whether `url` supports exact metadata backup & restore.
    static func backupKind(for url: URL, type: UTType? = nil) -> MetadataBackupKind? {
        let resolvedType = type ?? (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType
        let ext = url.pathExtension.lowercased()
        if resolvedType?.conforms(to: .pdf) == true || ext == "pdf" { return .pdf }
        if ["docx", "docm", "dotx"].contains(ext) || resolvedType?.conforms(to: OfficeMetadataReader.docxType) == true {
            return .docx
        }
        if ext == "odt" || resolvedType?.conforms(to: OfficeMetadataReader.odtType) == true {
            return .odt
        }
        if let resolvedType, resolvedType.conforms(to: .image),
           let id = imageDestinationType(for: resolvedType, url: url),
           ImageConversionEngine.writableTypes.contains(id) {
            return .image
        }
        return nil
    }

    // MARK: - Capture & Save / Load Backup

    /// Captures an exact `.lcmeta` backup snapshot from `url` off the main actor.
    static func capture(from url: URL, includeFileDates: Bool = true) async throws -> MetadataBackup {
        let report = await MetadataReaderService.read(from: url)
        return try await Task.detached(priority: .userInitiated) {
            try captureSync(from: url, report: report, includeFileDates: includeFileDates)
        }.value
    }

    /// Saves a `MetadataBackup` to a user-chosen `.lcmeta` location atomically.
    static func save(_ backup: MetadataBackup, to destination: URL) throws {
        let scoped = destination.startAccessingSecurityScopedResource()
        defer { if scoped { destination.stopAccessingSecurityScopedResource() } }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(backup)
        try data.write(to: destination, options: .atomic)
    }

    /// Loads and validates a `.lcmeta` backup file safely (strict JSON, bounded size).
    static func load(from url: URL) async throws -> MetadataBackup {
        try await Task.detached(priority: .userInitiated) {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let size = try FileStorageService.byteCount(at: url)
            guard size <= SafetyLimits.maxMetadataBackupBytes else {
                throw MetadataVaultError.backupTooLarge(size)
            }
            let data = try Data(contentsOf: url)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let backup: MetadataBackup
            do {
                backup = try decoder.decode(MetadataBackup.self, from: data)
            } catch {
                throw MetadataVaultError.invalidBackup("The file is not a valid LocalConvert metadata backup (.lcmeta).")
            }
            guard backup.formatVersion == MetadataBackup.currentVersion else {
                throw MetadataVaultError.invalidBackup("Unsupported backup format version \(backup.formatVersion).")
            }
            return backup
        }.value
    }

    /// Computes a Before → After tag diff previewing what restoring `backup` onto `targetReport` will change.
    static func previewDiff(current targetReport: MetadataReport, backup: MetadataBackup) -> [MetadataDiffRow] {
        // Compare metadata tags (exclude pure File · Size / File · Name technical entries).
        let ignoredRawKeys: Set<String> = [
            "File · Name", "File · Size", "File · UTType", "File · CreationDate", "File · ModificationDate",
        ]
        var before: [String: String] = [:]
        for entry in targetReport.entries where !ignoredRawKeys.contains(entry.rawKey) {
            before[entry.key] = entry.value
        }
        var after: [String: String] = [:]
        for tag in backup.displayTags where !ignoredRawKeys.contains(tag.rawKey) {
            after[tag.key] = tag.value
        }
        return MetadataInspector.diff(before: before, after: after)
    }

    // MARK: - Restore

    /// Restores `backup` onto `editedURL` and writes the result to `destinationURL`.
    ///
    /// Performs the rewrite inside an isolated temporary file first, then atomically exports to
    /// `destinationURL` and optionally restores the original filesystem Creation Date.
    static func restore(
        _ backup: MetadataBackup,
        onto editedURL: URL,
        to destinationURL: URL,
        options: MetadataRestoreOptions
    ) async throws -> MetadataRestoreResult {
        try await Task.detached(priority: .userInitiated) {
            let srcScoped = editedURL.startAccessingSecurityScopedResource()
            defer { if srcScoped { editedURL.stopAccessingSecurityScopedResource() } }
            let dstScoped = destinationURL.startAccessingSecurityScopedResource()
            defer { if dstScoped { destinationURL.stopAccessingSecurityScopedResource() } }

            guard let targetKind = backupKind(for: editedURL) else {
                throw MetadataVaultError.unsupportedFileType(editedURL.lastPathComponent)
            }
            guard targetKind == backup.kind else {
                throw MetadataVaultError.incompatibleKind(backup: backup.kind, target: targetKind)
            }

            let storage = FileStorageService()
            defer { try? FileManager.default.removeItem(at: storage.sessionDirectory) }
            return try performRestore(
                backup: backup,
                targetKind: targetKind,
                editedURL: editedURL,
                destinationURL: destinationURL,
                options: options,
                storage: storage
            )
        }.value
    }

    // MARK: - Lossless Strip Metadata (zero compression / zero quality loss)

    /// Strips identifying metadata from `sourceURL` and writes a clean copy to `destinationURL`
    /// without compressing or reducing quality (bit-exact for JPEG/HEIC/DOCX/ODT, lossless for PNG/TIFF/PDF).
    static func stripMetadata(from sourceURL: URL, to destinationURL: URL) async throws -> MetadataStripResult {
        try await Task.detached(priority: .userInitiated) {
            let srcScoped = sourceURL.startAccessingSecurityScopedResource()
            defer { if srcScoped { sourceURL.stopAccessingSecurityScopedResource() } }
            let dstScoped = destinationURL.startAccessingSecurityScopedResource()
            defer { if dstScoped { destinationURL.stopAccessingSecurityScopedResource() } }

            guard let kind = backupKind(for: sourceURL) else {
                throw MetadataVaultError.unsupportedFileType(sourceURL.lastPathComponent)
            }

            let storage = FileStorageService()
            defer { try? FileManager.default.removeItem(at: storage.sessionDirectory) }
            return try performStrip(
                kind: kind,
                sourceURL: sourceURL,
                destinationURL: destinationURL,
                storage: storage
            )
        }.value
    }

    private static func performStrip(
        kind: MetadataBackupKind,
        sourceURL: URL,
        destinationURL: URL,
        storage: FileStorageService
    ) throws -> MetadataStripResult {
        let jobID = UUID()
        let workDir = try storage.makeJobDirectory(for: jobID)
        defer { storage.discardJobDirectory(for: jobID) }

        let ext = sourceURL.pathExtension.isEmpty ? destinationURL.pathExtension : sourceURL.pathExtension
        let stagedURL = FileStorageService.uniqueURL(
            in: workDir,
            baseName: sourceURL.deletingPathExtension().lastPathComponent,
            pathExtension: ext.isEmpty ? nil : ext
        )

        let fidelity: Fidelity
        var verification: VerificationResult = .notApplicable
        var notes: [String] = []

        switch kind {
        case .image:
            let imageResult = try stripImageLosslessly(from: sourceURL, to: stagedURL)
            fidelity = imageResult.fidelity
            verification = imageResult.verification
            notes.append(contentsOf: imageResult.notes)
        case .pdf:
            try stripPDFLosslessly(from: sourceURL, to: stagedURL)
            fidelity = .lossless
            notes.append("Document info, catalog XMP, and embedded JPEG metadata removed without compressing pages or images.")
            notes.append(PDFConversionEngine.stripReport(for: stagedURL))
        case .docx:
            let existing = SafeZipReader.extractEntries(
                from: sourceURL,
                matching: ["docProps/core.xml", "docProps/app.xml", "docProps/custom.xml"]
            ).files
            var replacements: [String: Data] = [:]
            if existing["docProps/core.xml"] != nil {
                replacements["docProps/core.xml"] = Data(Self.emptyDocxCoreXML.utf8)
            }
            if existing["docProps/app.xml"] != nil {
                replacements["docProps/app.xml"] = Data(Self.emptyDocxAppXML.utf8)
            }
            if existing["docProps/custom.xml"] != nil {
                replacements["docProps/custom.xml"] = Data(Self.emptyDocxCustomXML.utf8)
            }
            if replacements.isEmpty {
                try FileManager.default.copyItem(at: sourceURL, to: stagedURL)
                notes.append("No Office metadata files were present; document copied byte-for-byte.")
            } else {
                let count = try SafeZipRewriter.replaceEntries(in: sourceURL, replacements: replacements, to: stagedURL)
                notes.append("Cleared \(count) Office metadata XML file(s); document text, styles, and media copied byte-for-byte.")
            }
            fidelity = .bitExact
        case .odt:
            let existing = SafeZipReader.extractEntries(from: sourceURL, matching: ["meta.xml"]).files
            if existing["meta.xml"] != nil {
                _ = try SafeZipRewriter.replaceEntries(
                    in: sourceURL,
                    replacements: ["meta.xml": Data(Self.emptyODTMetaXML.utf8)],
                    to: stagedURL
                )
                notes.append("Cleared meta.xml; document content and media copied byte-for-byte.")
            } else {
                try FileManager.default.copyItem(at: sourceURL, to: stagedURL)
                notes.append("No meta.xml was present; document copied byte-for-byte.")
            }
            fidelity = .bitExact
        }

        try storage.export(stagedURL, to: destinationURL)
        return MetadataStripResult(
            outputURL: destinationURL,
            fidelity: fidelity,
            verification: verification,
            notes: notes
        )
    }

    private static func stripImageLosslessly(
        from sourceURL: URL,
        to stagedURL: URL
    ) throws -> (fidelity: Fidelity, verification: VerificationResult, notes: [String]) {
        guard let source = CGImageSourceCreateWithURL(sourceURL as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetStatus(source) == .statusComplete,
              CGImageSourceGetCount(source) > 0,
              let sourceTypeID = CGImageSourceGetType(source) as String?
        else { throw ConversionError.unreadableSource(sourceURL) }

        try SafetyLimits.checkImage(source, at: 0, url: sourceURL)

        let isLossyContainer = [UTType.jpeg.identifier, UTType.heic.identifier, UTType.heif.identifier].contains(sourceTypeID)
        if isLossyContainer {
            // Bit-exact metadata strip: compressed DCT/HEVC bitstream is never decoded or re-encoded.
            try ImageConversionEngine.writeMetadataStrippedCopy(of: sourceURL, to: stagedURL)
            let verification = PixelVerifier.compare(original: sourceURL, converted: stagedURL)
            return (
                .bitExact,
                verification,
                ["EXIF, GPS, IPTC, and XMP stripped in place without re-compressing image data (orientation kept)."]
            )
        }

        // Lossless containers (PNG / TIFF): preserve every pixel losslessly without any quality loss.
        let frameCount = CGImageSourceGetCount(source)
        guard let destination = CGImageDestinationCreateWithURL(stagedURL as CFURL, sourceTypeID as CFString, frameCount, nil) else {
            throw MetadataVaultError.restoreFailed("No ImageIO writer available for \(sourceTypeID).")
        }
        let targetFormat: SupportedFormat = sourceTypeID == UTType.tiff.identifier ? .tiff : .png
        for index in 0..<frameCount {
            try SafetyLimits.checkImage(source, at: index, url: sourceURL)
            guard let cgImage = CGImageSourceCreateImageAtIndex(source, index, nil) else {
                throw ConversionError.unreadableSource(sourceURL)
            }
            let frame = ImageConversionEngine.frameProperties(source, at: index)
            var props = ImageConversionEngine.essentialProperties(from: frame, target: targetFormat)
            if targetFormat == .png {
                props[kCGImagePropertyPNGDictionary] = [kCGImagePropertyPNGCompressionFilter: 0xF8]
            } else if targetFormat == .tiff {
                var tiff: [CFString: Any] = [kCGImagePropertyTIFFCompression: 5]
                if let orientation = frame[kCGImagePropertyOrientation] {
                    tiff[kCGImagePropertyTIFFOrientation] = orientation
                }
                props[kCGImagePropertyTIFFDictionary] = tiff
            }
            CGImageDestinationAddImage(destination, cgImage, props as CFDictionary)
        }
        guard CGImageDestinationFinalize(destination) else {
            try? FileManager.default.removeItem(at: stagedURL)
            throw MetadataVaultError.restoreFailed("ImageIO could not finalize the cleaned image.")
        }
        let verification = PixelVerifier.compare(original: sourceURL, converted: stagedURL)
        return (
            .lossless,
            verification,
            ["EXIF, GPS, IPTC, and XMP stripped with lossless pixel preservation (no compression loss)."]
        )
    }

    private static func stripPDFLosslessly(from sourceURL: URL, to stagedURL: URL) throws {
        guard let original = PDFDocument(url: sourceURL) else {
            throw ConversionError.unreadableSource(sourceURL)
        }
        guard !original.isLocked else { throw MetadataVaultError.encryptedPDF }
        // Copy pages into a fresh PDFDocument (drops Info dictionary + catalog XMP) and save
        // WITHOUT any JPEG/screen-resolution compression options so pages & images stay intact.
        let clean = PDFConversionEngine.freshCopy(of: original)
        clean.documentAttributes = [:]
        guard clean.write(to: stagedURL) else {
            throw MetadataVaultError.restoreFailed("PDFKit could not write the cleaned PDF.")
        }
        // Length-preservingly blank EXIF/GPS/XMP inside embedded JPEGs without touching DCT data.
        try PDFConversionEngine.scrubEmbeddedJPEGs(at: stagedURL)
    }

    private static let emptyDocxCoreXML = """
    <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
    <cp:coreProperties xmlns:cp="http://schemas.openxmlformats.org/package/2006/metadata/core-properties" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:dcterms="http://purl.org/dc/terms/"/>
    """

    private static let emptyDocxAppXML = """
    <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
    <Properties xmlns="http://schemas.openxmlformats.org/officeDocument/2006/extended-properties"/>
    """

    private static let emptyDocxCustomXML = """
    <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
    <Properties xmlns="http://schemas.openxmlformats.org/officeDocument/2006/custom-properties"/>
    """

    private static let emptyODTMetaXML = """
    <?xml version="1.0" encoding="UTF-8"?>
    <office:document-meta xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" office:version="1.2"><office:meta/></office:document-meta>
    """

    // MARK: - Capture implementation

    private static func captureSync(
        from url: URL,
        report: MetadataReport,
        includeFileDates: Bool
    ) throws -> MetadataBackup {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        guard let kind = backupKind(for: url, type: report.contentType) else {
            throw MetadataVaultError.unsupportedFileType(url.lastPathComponent)
        }

        let values = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
        let fileCreationDate = includeFileDates ? values?.creationDate : nil
        let fileModificationDate = includeFileDates ? values?.contentModificationDate : nil

        var native = MetadataNativePayload()
        switch kind {
        case .image:
            let (xmp, plist) = try captureImagePayload(from: url)
            native.imageXMPData = xmp
            native.imagePropertiesPlist = plist
        case .pdf:
            let (attrs, created, modified) = try capturePDFPayload(from: url)
            native.pdfAttributes = attrs
            native.pdfCreationDate = created
            native.pdfModificationDate = modified
        case .docx:
            let targets: Set<String> = ["docProps/core.xml", "docProps/app.xml", "docProps/custom.xml"]
            let extracted = SafeZipReader.extractEntries(from: url, matching: targets)
            guard !extracted.files.isEmpty else {
                throw MetadataVaultError.invalidBackup("No Office metadata XML files were found in this Word document.")
            }
            native.archiveXMLFiles = extracted.files
        case .odt:
            let extracted = SafeZipReader.extractEntries(from: url, matching: ["meta.xml"])
            guard !extracted.files.isEmpty else {
                throw MetadataVaultError.invalidBackup("No meta.xml file was found in this OpenDocument file.")
            }
            native.archiveXMLFiles = extracted.files
        }

        let displayTags = report.entries.map {
            MetadataBackupTag(
                category: $0.category.rawValue,
                key: $0.key,
                rawKey: $0.rawKey,
                value: $0.value,
                isPrivacySensitive: $0.isPrivacySensitive
            )
        }

        return MetadataBackup(
            formatVersion: MetadataBackup.currentVersion,
            capturedAt: Date(),
            sourceFileName: url.lastPathComponent,
            sourceUTTypeIdentifier: report.contentType?.identifier,
            kind: kind,
            fileCreationDate: fileCreationDate,
            fileModificationDate: fileModificationDate,
            displayTags: displayTags,
            native: native
        )
    }

    private static func captureImagePayload(from url: URL) throws -> (xmp: Data?, plist: Data?) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0
        else { throw ConversionError.unreadableSource(url) }

        let xmpData: Data? = CGImageSourceCopyMetadataAtIndex(source, 0, nil).flatMap {
            CGImageMetadataCreateXMPData($0, nil) as Data?
        }

        var plistData: Data?
        if let rawProps = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any] {
            let metadataKeys: Set<String> = [
                kCGImagePropertyTIFFDictionary as String,
                kCGImagePropertyExifDictionary as String,
                kCGImagePropertyExifAuxDictionary as String,
                kCGImagePropertyGPSDictionary as String,
                kCGImagePropertyIPTCDictionary as String,
                kCGImagePropertyPNGDictionary as String,
                kCGImagePropertyGIFDictionary as String,
                kCGImagePropertyJFIFDictionary as String,
                kCGImagePropertyMakerAppleDictionary as String,
                kCGImagePropertyDPIWidth as String,
                kCGImagePropertyDPIHeight as String,
                kCGImagePropertyOrientation as String,
            ]
            var filtered: [String: Any] = [:]
            for (k, v) in rawProps where metadataKeys.contains(k) {
                if let sanitized = sanitizeForPlist(v) {
                    filtered[k] = sanitized
                }
            }
            if !filtered.isEmpty {
                plistData = try? PropertyListSerialization.data(fromPropertyList: filtered, format: .binary, options: 0)
            }
        }
        return (xmpData, plistData)
    }

    private static func capturePDFPayload(from url: URL) throws -> ([String: String], Date?, Date?) {
        guard let document = PDFDocument(url: url) else {
            throw ConversionError.unreadableSource(url)
        }
        guard !document.isLocked else { throw MetadataVaultError.encryptedPDF }
        var attrs: [String: String] = [:]
        var created: Date?
        var modified: Date?

        if let raw = document.documentAttributes {
            let stringMap: [(PDFDocumentAttribute, String)] = [
                (.titleAttribute, "Title"),
                (.authorAttribute, "Author"),
                (.subjectAttribute, "Subject"),
                (.creatorAttribute, "Creator"),
                (.producerAttribute, "Producer"),
            ]
            for (attr, key) in stringMap {
                if let text = raw[attr] as? String, !text.isEmpty {
                    attrs[key] = text
                }
            }
            if let keywords = raw[PDFDocumentAttribute.keywordsAttribute] as? [String], !keywords.isEmpty {
                attrs["Keywords"] = keywords.joined(separator: ", ")
            } else if let keywordStr = raw[PDFDocumentAttribute.keywordsAttribute] as? String, !keywordStr.isEmpty {
                attrs["Keywords"] = keywordStr
            }
            created = raw[PDFDocumentAttribute.creationDateAttribute] as? Date
            modified = raw[PDFDocumentAttribute.modificationDateAttribute] as? Date
        }
        return (attrs, created, modified)
    }

    // MARK: - Restore implementation

    private static func performRestore(
        backup: MetadataBackup,
        targetKind: MetadataBackupKind,
        editedURL: URL,
        destinationURL: URL,
        options: MetadataRestoreOptions,
        storage: FileStorageService
    ) throws -> MetadataRestoreResult {
        let jobID = UUID()
        let workDir = try storage.makeJobDirectory(for: jobID)
        defer { storage.discardJobDirectory(for: jobID) }

        let ext = editedURL.pathExtension.isEmpty ? destinationURL.pathExtension : editedURL.pathExtension
        let stagedURL = FileStorageService.uniqueURL(
            in: workDir,
            baseName: editedURL.deletingPathExtension().lastPathComponent,
            pathExtension: ext.isEmpty ? nil : ext
        )

        let fidelity: Fidelity
        var verification: VerificationResult = .notApplicable
        var notes: [String] = []

        switch targetKind {
        case .image:
            let imageResult = try restoreImage(
                backup: backup,
                editedURL: editedURL,
                to: stagedURL,
                preserveGeometry: options.preserveEditedOrientationAndDimensions
            )
            fidelity = imageResult.fidelity
            verification = imageResult.verification
            notes.append(contentsOf: imageResult.notes)
        case .pdf:
            try restorePDF(backup: backup, editedURL: editedURL, to: stagedURL)
            fidelity = .lossless
            notes.append("PDF Document Info metadata restored without re-compressing pages or images.")
        case .docx, .odt:
            guard let xmlFiles = backup.native.archiveXMLFiles, !xmlFiles.isEmpty else {
                throw MetadataVaultError.invalidBackup("Backup does not contain Office XML metadata.")
            }
            let replacedCount = try SafeZipRewriter.replaceEntries(
                in: editedURL,
                replacements: xmlFiles,
                to: stagedURL
            )
            fidelity = .bitExact
            notes.append("Restored \(replacedCount) exact XML metadata file(s); document content and media copied byte-for-byte.")
        }

        // Export atomically to user-chosen destination.
        try storage.export(stagedURL, to: destinationURL)

        // Apply original filesystem Creation Date AFTER export so copy/replace doesn't overwrite it.
        var restoredCreationDate: Date?
        if options.restoreFileCreationDate, let originalCreation = backup.fileCreationDate {
            try FileManager.default.setAttributes(
                [.creationDate: originalCreation],
                ofItemAtPath: destinationURL.path
            )
            restoredCreationDate = originalCreation
            notes.append("Original filesystem Creation Date restored (\(originalCreation.formatted(date: .abbreviated, time: .standard))).")
        }

        return MetadataRestoreResult(
            outputURL: destinationURL,
            fidelity: fidelity,
            verification: verification,
            creationDateRestored: restoredCreationDate,
            notes: notes
        )
    }

    private static func restoreImage(
        backup: MetadataBackup,
        editedURL: URL,
        to stagedURL: URL,
        preserveGeometry: Bool
    ) throws -> (fidelity: Fidelity, verification: VerificationResult, notes: [String]) {
        guard let source = CGImageSourceCreateWithURL(editedURL as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetStatus(source) == .statusComplete,
              CGImageSourceGetCount(source) > 0,
              let sourceTypeID = CGImageSourceGetType(source) as String?
        else { throw ConversionError.unreadableSource(editedURL) }

        try SafetyLimits.checkImage(source, at: 0, url: editedURL)

        let editedFrame = ImageConversionEngine.frameProperties(source, at: 0)
        let editedOrientation = editedFrame[kCGImagePropertyOrientation] as? NSNumber

        // Rebuild CGImageMetadata from XMP bytes (if present in backup).
        let mutableMetadata: CGMutableImageMetadata? = backup.native.imageXMPData.flatMap { xmpData in
            guard let parsed = CGImageMetadataCreateFromXMPData(xmpData as CFData) else { return nil }
            return CGImageMetadataCreateMutableCopy(parsed)
        }
        if let mutableMetadata, preserveGeometry {
            // Keep edited file's pixel geometry & upright orientation so cropped/rotated edits stay valid.
            for tagPath in ["exif:PixelXDimension", "exif:PixelYDimension", "tiff:ImageWidth", "tiff:ImageLength"] {
                CGImageMetadataRemoveTagWithPath(mutableMetadata, nil, tagPath as CFString)
            }
            if let editedOrientation {
                CGImageMetadataSetValueMatchingImageProperty(
                    mutableMetadata, kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFOrientation, editedOrientation
                )
            } else {
                CGImageMetadataRemoveTagWithPath(mutableMetadata, nil, "tiff:Orientation" as CFString)
            }
        }

        // Rebuild ImageIO property dictionary from binary plist backup (if present).
        var restoredProps: [CFString: Any] = [:]
        if let plistData = backup.native.imagePropertiesPlist,
           let rawDict = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any] {
            for (k, v) in rawDict { restoredProps[k as CFString] = v }
        }
        if preserveGeometry {
            restoredProps[kCGImagePropertyOrientation] = editedOrientation
            if var tiff = restoredProps[kCGImagePropertyTIFFDictionary] as? [String: Any] {
                if let editedOrientation {
                    tiff[kCGImagePropertyTIFFOrientation as String] = editedOrientation
                } else {
                    tiff.removeValue(forKey: kCGImagePropertyTIFFOrientation as String)
                }
                tiff.removeValue(forKey: "ImageWidth")
                tiff.removeValue(forKey: "ImageLength")
                restoredProps[kCGImagePropertyTIFFDictionary] = tiff
            }
            if var exif = restoredProps[kCGImagePropertyExifDictionary] as? [String: Any] {
                exif.removeValue(forKey: kCGImagePropertyExifPixelXDimension as String)
                exif.removeValue(forKey: kCGImagePropertyExifPixelYDimension as String)
                restoredProps[kCGImagePropertyExifDictionary] = exif
            }
        }

        let isLossyContainer = [UTType.jpeg.identifier, UTType.heic.identifier, UTType.heif.identifier].contains(sourceTypeID)

        // Path 1: Bit-exact in-place rewrite for lossy containers (JPEG / HEIC — never decodes pixels).
        if isLossyContainer {
            guard let mutableMetadata,
                  let destination = CGImageDestinationCreateWithURL(stagedURL as CFURL, sourceTypeID as CFString, CGImageSourceGetCount(source), nil)
            else {
                throw MetadataVaultError.restoreFailed("Backup lacks XMP metadata needed for bit-exact JPEG/HEIC rewrite.")
            }
            let copyOptions: [CFString: Any] = [
                kCGImageDestinationMetadata: mutableMetadata,
                kCGImageDestinationMergeMetadata: false,
            ]
            var cfError: Unmanaged<CFError>?
            guard CGImageDestinationCopyImageSource(destination, source, copyOptions as CFDictionary, &cfError) else {
                try? FileManager.default.removeItem(at: stagedURL)
                let reason = cfError?.takeRetainedValue().localizedDescription ?? "ImageIO could not rewrite metadata in place."
                throw MetadataVaultError.restoreFailed("\(reason) Refused to re-encode lossily.")
            }
            let verification = PixelVerifier.compare(original: editedURL, converted: stagedURL)
            var notes = ["Metadata restored in place without decoding or re-compressing image data (bit-exact)."]
            if preserveGeometry {
                notes.append("Edited image orientation and dimensions were preserved.")
            }
            return (.bitExact, verification, notes)
        }

        // Path 2: Lossless containers (PNG / TIFF) — write full ImageIO property dictionaries losslessly.
        let frameCount = CGImageSourceGetCount(source)
        guard let destination = CGImageDestinationCreateWithURL(stagedURL as CFURL, sourceTypeID as CFString, frameCount, nil) else {
            throw MetadataVaultError.restoreFailed("No ImageIO writer available for \(sourceTypeID).")
        }
        if sourceTypeID == UTType.png.identifier {
            var png = (restoredProps[kCGImagePropertyPNGDictionary] as? [String: Any]) ?? [:]
            png[kCGImagePropertyPNGCompressionFilter as String] = 0xF8
            restoredProps[kCGImagePropertyPNGDictionary] = png
        } else if sourceTypeID == UTType.tiff.identifier {
            var tiff = (restoredProps[kCGImagePropertyTIFFDictionary] as? [String: Any]) ?? [:]
            tiff[kCGImagePropertyTIFFCompression as String] = 5 // LZW
            restoredProps[kCGImagePropertyTIFFDictionary] = tiff
        }

        for index in 0..<frameCount {
            try SafetyLimits.checkImage(source, at: index, url: editedURL)
            guard let cgImage = CGImageSourceCreateImageAtIndex(source, index, nil) else {
                throw ConversionError.unreadableSource(editedURL)
            }
            CGImageDestinationAddImage(destination, cgImage, restoredProps as CFDictionary)
        }
        guard CGImageDestinationFinalize(destination) else {
            try? FileManager.default.removeItem(at: stagedURL)
            throw MetadataVaultError.restoreFailed("ImageIO could not finalize the restored image.")
        }
        let verification = PixelVerifier.compare(original: editedURL, converted: stagedURL)
        var notes = ["Metadata restored with lossless re-encoding."]
        if preserveGeometry {
            notes.append("Edited image orientation and dimensions were preserved.")
        }
        return (.lossless, verification, notes)
    }

    private static func restorePDF(backup: MetadataBackup, editedURL: URL, to stagedURL: URL) throws {
        guard let document = PDFDocument(url: editedURL) else {
            throw ConversionError.unreadableSource(editedURL)
        }
        guard !document.isLocked else { throw MetadataVaultError.encryptedPDF }

        var attrs: [PDFDocumentAttribute: Any] = [:]
        if let saved = backup.native.pdfAttributes {
            if let v = saved["Title"] { attrs[.titleAttribute] = v }
            if let v = saved["Author"] { attrs[.authorAttribute] = v }
            if let v = saved["Subject"] { attrs[.subjectAttribute] = v }
            if let v = saved["Creator"] { attrs[.creatorAttribute] = v }
            if let v = saved["Producer"] { attrs[.producerAttribute] = v }
            if let v = saved["Keywords"] {
                let list = v.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                attrs[.keywordsAttribute] = list
            }
        }
        if let created = backup.native.pdfCreationDate { attrs[.creationDateAttribute] = created }
        if let modified = backup.native.pdfModificationDate { attrs[.modificationDateAttribute] = modified }

        document.documentAttributes = attrs
        guard document.write(to: stagedURL) else {
            throw MetadataVaultError.restoreFailed("PDFKit could not write the restored PDF.")
        }
    }

    // MARK: - Helpers

    private static func imageDestinationType(for type: UTType, url: URL) -> String? {
        if type.conforms(to: .jpeg) { return UTType.jpeg.identifier }
        if type.conforms(to: .heic) { return UTType.heic.identifier }
        if type.conforms(to: .png) { return UTType.png.identifier }
        if type.conforms(to: .tiff) { return UTType.tiff.identifier }
        switch url.pathExtension.lowercased() {
        case "jpg", "jpeg": return UTType.jpeg.identifier
        case "heic": return UTType.heic.identifier
        case "png": return UTType.png.identifier
        case "tif", "tiff": return UTType.tiff.identifier
        default: return nil
        }
    }

    private static func sanitizeForPlist(_ value: Any) -> Any? {
        if value is String || value is NSNumber || value is Date || value is Data {
            return value
        }
        if let array = value as? [Any] {
            return array.compactMap(sanitizeForPlist)
        }
        if let dict = value as? [String: Any] {
            var out: [String: Any] = [:]
            for (k, v) in dict {
                if let clean = sanitizeForPlist(v) { out[k] = clean }
            }
            return out
        }
        return nil
    }
}

// MARK: - Lossless in-memory ZIP entry rewriter (for .docx & .odt metadata restore)

/// Rewrites a ZIP archive while copying every non-replaced entry's compressed payload verbatim
/// (zero decompression/recompression of document body or embedded media).
enum SafeZipRewriter {
    private struct CDRecord {
        let name: String
        let nameData: Data
        let versionMadeBy: UInt16
        let versionNeeded: UInt16
        let flags: UInt16
        let method: UInt16
        let modTime: UInt16
        let modDate: UInt16
        let crc32: UInt32
        let compressedSize: UInt32
        let uncompressedSize: UInt32
        let extra: Data
        let comment: Data
        let internalAttrs: UInt16
        let externalAttrs: UInt32
        let localHeaderOffset: UInt64
    }

    /// Replaces matching entries (or appends missing ones) and writes a valid ZIP to `destinationURL`.
    @discardableResult
    static func replaceEntries(
        in sourceURL: URL,
        replacements: [String: Data],
        to destinationURL: URL
    ) throws -> Int {
        let fileSize = try FileStorageService.byteCount(at: sourceURL)
        guard fileSize >= 22, fileSize <= SafetyLimits.maxDocumentInspectionBytes else {
            throw MetadataVaultError.restoreFailed("Archive size is outside the safe inspection range.")
        }
        guard let handle = try? FileHandle(forReadingFrom: sourceURL) else {
            throw ConversionError.unreadableSource(sourceURL)
        }
        defer { try? handle.close() }

        let totalFileSize = UInt64(fileSize)
        let tailWindow = min(totalFileSize, 65_557)
        try handle.seek(toOffset: totalFileSize - tailWindow)
        guard let tailData = try handle.read(upToCount: Int(tailWindow)),
              let eocdOffset = findEOCD(in: tailData)
        else { throw MetadataVaultError.restoreFailed("Could not locate ZIP central directory.") }

        let totalEntries = Int(readUInt16LE(tailData, at: eocdOffset + 10))
        let cdSize = UInt64(readUInt32LE(tailData, at: eocdOffset + 12))
        let cdOffset = UInt64(readUInt32LE(tailData, at: eocdOffset + 16))
        guard totalEntries <= SafetyLimits.maxZipEntries,
              cdSize <= 32 * 1024 * 1024,
              cdOffset <= totalFileSize,
              cdSize <= totalFileSize - cdOffset
        else { throw MetadataVaultError.restoreFailed("ZIP central directory header is out of bounds.") }

        try handle.seek(toOffset: cdOffset)
        guard let cdData = try handle.read(upToCount: Int(cdSize)), UInt64(cdData.count) == cdSize else {
            throw MetadataVaultError.restoreFailed("Could not read ZIP central directory.")
        }

        // Parse existing Central Directory records.
        var records: [CDRecord] = []
        var cursor = 0
        while cursor + 46 <= cdData.count, records.count < totalEntries {
            guard readUInt32LE(cdData, at: cursor) == 0x0201_4B50 else { break }
            let nameLen = Int(readUInt16LE(cdData, at: cursor + 28))
            let extraLen = Int(readUInt16LE(cdData, at: cursor + 30))
            let commentLen = Int(readUInt16LE(cdData, at: cursor + 32))
            let end = cursor + 46 + nameLen + extraLen + commentLen
            guard end <= cdData.count else { break }

            let nameSlice = cdData[(cursor + 46)..<(cursor + 46 + nameLen)]
            let extraSlice = cdData[(cursor + 46 + nameLen)..<(cursor + 46 + nameLen + extraLen)]
            let commentSlice = cdData[(cursor + 46 + nameLen + extraLen)..<end]

            records.append(CDRecord(
                name: String(decoding: nameSlice, as: UTF8.self),
                nameData: Data(nameSlice),
                versionMadeBy: readUInt16LE(cdData, at: cursor + 4),
                versionNeeded: readUInt16LE(cdData, at: cursor + 6),
                flags: readUInt16LE(cdData, at: cursor + 8),
                method: readUInt16LE(cdData, at: cursor + 10),
                modTime: readUInt16LE(cdData, at: cursor + 12),
                modDate: readUInt16LE(cdData, at: cursor + 14),
                crc32: readUInt32LE(cdData, at: cursor + 16),
                compressedSize: readUInt32LE(cdData, at: cursor + 20),
                uncompressedSize: readUInt32LE(cdData, at: cursor + 24),
                extra: Data(extraSlice),
                comment: Data(commentSlice),
                internalAttrs: readUInt16LE(cdData, at: cursor + 36),
                externalAttrs: readUInt32LE(cdData, at: cursor + 38),
                localHeaderOffset: UInt64(readUInt32LE(cdData, at: cursor + 42))
            ))
            cursor = end
        }

        var output = Data()
        var newCD = Data()
        var writtenNames = Set<String>()
        var replacedCount = 0
        var outEntryCount = 0

        func writeEntry(
            nameData: Data,
            versionMadeBy: UInt16,
            versionNeeded: UInt16,
            flags: UInt16,
            method: UInt16,
            modTime: UInt16,
            modDate: UInt16,
            crc32: UInt32,
            compressedData: Data,
            uncompressedSize: UInt32,
            extra: Data,
            comment: Data,
            internalAttrs: UInt16,
            externalAttrs: UInt32
        ) {
            let localOffset = UInt32(output.count)
            // Clear bit 3 (data descriptor) because we write true CRC & sizes in the local header.
            let cleanFlags = flags & ~UInt16(0x0008)
            let compSize = UInt32(compressedData.count)

            // Local file header
            appendUInt32(&output, 0x0403_4B50)
            appendUInt16(&output, versionNeeded)
            appendUInt16(&output, cleanFlags)
            appendUInt16(&output, method)
            appendUInt16(&output, modTime)
            appendUInt16(&output, modDate)
            appendUInt32(&output, crc32)
            appendUInt32(&output, compSize)
            appendUInt32(&output, uncompressedSize)
            appendUInt16(&output, UInt16(nameData.count))
            appendUInt16(&output, UInt16(extra.count))
            output.append(nameData)
            output.append(extra)
            output.append(compressedData)

            // Central directory record
            appendUInt32(&newCD, 0x0201_4B50)
            appendUInt16(&newCD, versionMadeBy)
            appendUInt16(&newCD, versionNeeded)
            appendUInt16(&newCD, cleanFlags)
            appendUInt16(&newCD, method)
            appendUInt16(&newCD, modTime)
            appendUInt16(&newCD, modDate)
            appendUInt32(&newCD, crc32)
            appendUInt32(&newCD, compSize)
            appendUInt32(&newCD, uncompressedSize)
            appendUInt16(&newCD, UInt16(nameData.count))
            appendUInt16(&newCD, UInt16(extra.count))
            appendUInt16(&newCD, UInt16(comment.count))
            appendUInt16(&newCD, 0)
            appendUInt16(&newCD, internalAttrs)
            appendUInt32(&newCD, externalAttrs)
            appendUInt32(&newCD, localOffset)
            newCD.append(nameData)
            newCD.append(extra)
            newCD.append(comment)
            outEntryCount += 1
        }

        for record in records {
            writtenNames.insert(record.name)
            if let replacement = replacements[record.name] {
                guard replacement.count <= SafetyLimits.maxMetadataPayloadBytes else { continue }
                let (method, payload) = encodeDeflateOrStore(replacement)
                writeEntry(
                    nameData: record.nameData,
                    versionMadeBy: record.versionMadeBy,
                    versionNeeded: 20,
                    flags: 0x0800, // UTF-8
                    method: method,
                    modTime: record.modTime,
                    modDate: record.modDate,
                    crc32: computeCRC32(replacement),
                    compressedData: payload,
                    uncompressedSize: UInt32(replacement.count),
                    extra: Data(),
                    comment: Data(),
                    internalAttrs: 0,
                    externalAttrs: record.externalAttrs
                )
                replacedCount += 1
            } else {
                // Copy original entry's raw compressed bytes verbatim.
                guard record.localHeaderOffset + 30 <= totalFileSize else {
                    throw MetadataVaultError.restoreFailed("Corrupt local header offset for \(record.name).")
                }
                try handle.seek(toOffset: record.localHeaderOffset)
                guard let local = try handle.read(upToCount: 30), local.count == 30,
                      readUInt32LE(local, at: 0) == 0x0403_4B50
                else { throw MetadataVaultError.restoreFailed("Invalid local header for \(record.name).") }

                let localNameLen = UInt64(readUInt16LE(local, at: 26))
                let localExtraLen = UInt64(readUInt16LE(local, at: 28))
                let dataStart = record.localHeaderOffset + 30 + localNameLen + localExtraLen
                let compLen = UInt64(record.compressedSize)
                guard dataStart <= totalFileSize, compLen <= totalFileSize - dataStart else {
                    throw MetadataVaultError.restoreFailed("Truncated payload for \(record.name).")
                }
                let rawPayload: Data
                if compLen == 0 {
                    rawPayload = Data()
                } else {
                    try handle.seek(toOffset: dataStart)
                    guard let bytes = try handle.read(upToCount: Int(compLen)), UInt64(bytes.count) == compLen else {
                        throw MetadataVaultError.restoreFailed("Could not read payload for \(record.name).")
                    }
                    rawPayload = bytes
                }

                writeEntry(
                    nameData: record.nameData,
                    versionMadeBy: record.versionMadeBy,
                    versionNeeded: record.versionNeeded,
                    flags: record.flags,
                    method: record.method,
                    modTime: record.modTime,
                    modDate: record.modDate,
                    crc32: record.crc32,
                    compressedData: rawPayload,
                    uncompressedSize: record.uncompressedSize,
                    extra: record.extra,
                    comment: record.comment,
                    internalAttrs: record.internalAttrs,
                    externalAttrs: record.externalAttrs
                )
            }
        }

        // Append any backed-up metadata XML that was stripped from the edited archive.
        for (name, replacement) in replacements.sorted(by: { $0.key < $1.key }) where !writtenNames.contains(name) {
            guard replacement.count <= SafetyLimits.maxMetadataPayloadBytes else { continue }
            let (method, payload) = encodeDeflateOrStore(replacement)
            writeEntry(
                nameData: Data(name.utf8),
                versionMadeBy: 20,
                versionNeeded: 20,
                flags: 0x0800,
                method: method,
                modTime: 0,
                modDate: 0,
                crc32: computeCRC32(replacement),
                compressedData: payload,
                uncompressedSize: UInt32(replacement.count),
                extra: Data(),
                comment: Data(),
                internalAttrs: 0,
                externalAttrs: 0
            )
            replacedCount += 1
        }

        let newCDOffset = UInt32(output.count)
        let newCDSize = UInt32(newCD.count)
        output.append(newCD)

        // End of Central Directory (EOCD)
        appendUInt32(&output, 0x0605_4B50)
        appendUInt16(&output, 0)
        appendUInt16(&output, 0)
        appendUInt16(&output, UInt16(outEntryCount))
        appendUInt16(&output, UInt16(outEntryCount))
        appendUInt32(&output, newCDSize)
        appendUInt32(&output, newCDOffset)
        appendUInt16(&output, 0)

        try output.write(to: destinationURL, options: .atomic)
        return replacedCount
    }

    private static func encodeDeflateOrStore(_ input: Data) -> (method: UInt16, payload: Data) {
        guard !input.isEmpty else { return (0, Data()) }
        let capacity = input.count + 64
        var compressed = Data(count: capacity)
        let written: Int = input.withUnsafeBytes { src in
            compressed.withUnsafeMutableBytes { dst in
                guard let s = src.bindMemory(to: UInt8.self).baseAddress,
                      let d = dst.bindMemory(to: UInt8.self).baseAddress
                else { return 0 }
                return compression_encode_buffer(d, capacity, s, input.count, nil, COMPRESSION_ZLIB)
            }
        }
        if written > 0, written < input.count {
            compressed.count = written
            return (8, compressed)
        }
        return (0, input)
    }

    /// Standard IEEE 802.3 CRC-32 (ZIP specification).
    private static let crcTable: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 {
            c = (c & 1) != 0 ? (0xEDB8_8320 ^ (c >> 1)) : (c >> 1)
        }
        return c
    }

    static func computeCRC32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc = crcTable[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
        }
        return crc ^ 0xFFFF_FFFF
    }

    private static func findEOCD(in data: Data) -> Int? {
        guard data.count >= 22 else { return nil }
        for offset in stride(from: data.count - 22, through: 0, by: -1) {
            if readUInt32LE(data, at: offset) == 0x0605_4B50 {
                let commentLen = Int(readUInt16LE(data, at: offset + 20))
                if offset + 22 + commentLen == data.count { return offset }
            }
        }
        return nil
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

    private static func appendUInt16(_ data: inout Data, _ value: UInt16) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func appendUInt32(_ data: inout Data, _ value: UInt32) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }
}
