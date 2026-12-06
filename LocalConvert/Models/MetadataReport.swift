import Foundation
import UniformTypeIdentifiers

/// Logical grouping for metadata tags in the dedicated Metadata workspace.
enum MetadataCategory: String, CaseIterable, Identifiable, Sendable {
    case privacy = "Privacy & Location"
    case camera = "Camera & EXIF"
    case document = "Document & Author"
    case iptcXMP = "IPTC & XMP"
    case technical = "File & Technical"
    case other = "Other Tags"

    var id: String { rawValue }

    var symbolName: String {
        switch self {
        case .privacy: "location.viewfinder"
        case .camera: "camera"
        case .document: "doc.text"
        case .iptcXMP: "tag"
        case .technical: "info.circle"
        case .other: "list.bullet.rectangle"
        }
    }
}

/// A single metadata key/value discovered in a file.
struct MetadataEntry: Identifiable, Hashable, Sendable {
    let id: String
    let category: MetadataCategory
    let key: String
    let rawKey: String
    let value: String
    let isPrivacySensitive: Bool

    init(
        category: MetadataCategory,
        key: String,
        rawKey: String? = nil,
        value: String,
        isPrivacySensitive: Bool = false
    ) {
        let resolvedRaw = rawKey ?? key
        self.id = "\(category.rawValue)|\(resolvedRaw)|\(key)"
        self.category = category
        self.key = key
        self.rawKey = resolvedRaw
        self.value = value
        self.isPrivacySensitive = isPrivacySensitive
    }
}

/// Complete read-only metadata report for one inspected file.
struct MetadataReport: Sendable {
    let url: URL
    let fileName: String
    let contentType: UTType?
    let kindLabel: String
    let byteCount: Int64
    let entries: [MetadataEntry]
    let warnings: [String]

    var privacyEntries: [MetadataEntry] {
        entries.filter(\.isPrivacySensitive)
    }

    var availableCategories: [MetadataCategory] {
        MetadataCategory.allCases.filter { category in
            if category == .privacy { return !privacyEntries.isEmpty }
            return entries.contains { $0.category == category }
        }
    }

    func count(for category: MetadataCategory) -> Int {
        if category == .privacy { return privacyEntries.count }
        return entries.filter { $0.category == category }.count
    }

    func filteredEntries(category: MetadataCategory?, searchText: String) -> [MetadataEntry] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return entries.filter { entry in
            let matchesCategory: Bool
            if let category {
                matchesCategory = category == .privacy ? entry.isPrivacySensitive : entry.category == category
            } else {
                matchesCategory = true
            }
            guard matchesCategory else { return false }
            guard !query.isEmpty else { return true }
            return entry.key.lowercased().contains(query)
                || entry.rawKey.lowercased().contains(query)
                || entry.value.lowercased().contains(query)
        }
    }

    /// Formats the report as pretty-printed JSON for clipboard export.
    func exportJSON() -> String {
        struct ExportPayload: Encodable {
            struct ExportEntry: Encodable {
                let category: String
                let key: String
                let rawKey: String
                let value: String
                let privacySensitive: Bool
            }
            let fileName: String
            let kind: String
            let byteCount: Int64
            let warnings: [String]
            let entries: [ExportEntry]
        }

        let payload = ExportPayload(
            fileName: fileName,
            kind: kindLabel,
            byteCount: byteCount,
            warnings: warnings,
            entries: entries.map {
                .init(
                    category: $0.category.rawValue,
                    key: $0.key,
                    rawKey: $0.rawKey,
                    value: $0.value,
                    privacySensitive: $0.isPrivacySensitive
                )
            }
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(payload),
              let string = String(data: data, encoding: .utf8)
        else { return "{}" }
        return string
    }
}
