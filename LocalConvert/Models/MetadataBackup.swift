import Foundation
import UniformTypeIdentifiers

/// Family of file whose exact native metadata can be backed up and restored losslessly.
enum MetadataBackupKind: String, Codable, Sendable, Equatable {
    case image
    case pdf
    case docx
    case odt

    var displayName: String {
        switch self {
        case .image: "Image"
        case .pdf: "PDF Document"
        case .docx: "Word Document (.docx)"
        case .odt: "OpenDocument Text (.odt)"
        }
    }
}

/// Human-readable tag snapshot stored inside a `.lcmeta` backup for previewing before restore.
struct MetadataBackupTag: Codable, Hashable, Identifiable, Sendable {
    let category: String
    let key: String
    let rawKey: String
    let value: String
    let isPrivacySensitive: Bool

    var id: String { "\(category)|\(rawKey)|\(key)" }
}

/// Exact native metadata payload serialized inside `.lcmeta` so restoration does not lose typed tags.
struct MetadataNativePayload: Codable, Sendable, Equatable {
    /// ImageIO `CGImageMetadataCreateXMPData` XML bytes (EXIF, TIFF, GPS, IPTC, XMP).
    var imageXMPData: Data?
    /// Safe binary PropertyList of ImageIO metadata dictionaries (fallback/supplement for PNG/TIFF/EXIF).
    var imagePropertiesPlist: Data?
    /// PDF Document Info attributes (Title, Author, Subject, Creator, Producer, Keywords, CreationDate, ModDate).
    var pdfAttributes: [String: String]?
    /// PDF creation/modification dates stored as ISO-8601 when available.
    var pdfCreationDate: Date?
    var pdfModificationDate: Date?
    /// Exact raw XML files inside `.docx` (`docProps/core.xml`, `docProps/app.xml`, `docProps/custom.xml`) or `.odt` (`meta.xml`).
    var archiveXMLFiles: [String: Data]?
}

/// Portable, versioned `.lcmeta` metadata backup file.
struct MetadataBackup: Codable, Sendable, Equatable {
    static let currentVersion = 1
    static let fileExtension = "lcmeta"
    static let contentType = UTType(filenameExtension: fileExtension, conformingTo: .json) ?? .json

    let formatVersion: Int
    let capturedAt: Date
    let sourceFileName: String
    let sourceUTTypeIdentifier: String?
    let kind: MetadataBackupKind
    /// Original filesystem Creation Date (`URLResourceValues.creationDate`), if captured.
    let fileCreationDate: Date?
    /// Original filesystem Modification Date (`URLResourceValues.contentModificationDate`), if captured.
    let fileModificationDate: Date?
    /// Readable summary of the backed-up tags (used to preview Before → After diff).
    let displayTags: [MetadataBackupTag]
    /// Exact native payload written back on restore.
    let native: MetadataNativePayload
}

/// User-configurable options when restoring a `.lcmeta` backup onto an edited file.
struct MetadataRestoreOptions: Sendable, Equatable {
    /// Keep the edited image's current orientation & pixel dimensions so cropped/rotated edits stay upright.
    var preserveEditedOrientationAndDimensions = true
    /// Apply the backup's original filesystem Creation Date to the restored output file.
    var restoreFileCreationDate = true
}

/// Result of restoring metadata onto a file.
struct MetadataRestoreResult: Sendable {
    let outputURL: URL
    let fidelity: Fidelity
    let verification: VerificationResult
    let creationDateRestored: Date?
    let notes: [String]
}

/// Result of stripping metadata in the Metadata section without any compression or quality loss.
struct MetadataStripResult: Sendable {
    let outputURL: URL
    let fidelity: Fidelity
    let verification: VerificationResult
    let notes: [String]
}

enum MetadataVaultError: LocalizedError {
    case unsupportedFileType(String)
    case backupTooLarge(Int64)
    case invalidBackup(String)
    case incompatibleKind(backup: MetadataBackupKind, target: MetadataBackupKind)
    case encryptedPDF
    case restoreFailed(String)

    var errorDescription: String? {
        switch self {
        case let .unsupportedFileType(name):
            "Metadata backup & restore is supported for Images (JPEG, HEIC, PNG, TIFF), PDF, Word (.docx), and OpenDocument (.odt) files — not “\(name)”."
        case let .backupTooLarge(bytes):
            "Backup file (\(ByteCount.format(bytes))) exceeds the \(ByteCount.format(SafetyLimits.maxMetadataBackupBytes)) safety limit."
        case let .invalidBackup(reason):
            "Could not read metadata backup: \(reason)"
        case let .incompatibleKind(backup, target):
            "This backup is from a \(backup.displayName) and cannot be restored onto a \(target.displayName)."
        case .encryptedPDF:
            "The PDF is password protected and cannot be modified."
        case let .restoreFailed(reason):
            "Restoring metadata failed: \(reason)"
        }
    }
}
