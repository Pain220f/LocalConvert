import AppKit
import UniformTypeIdentifiers

/// `NSOpenPanel` / `NSSavePanel` wrappers. Under the App Sandbox these panels (and drag & drop) are
/// the only way the app gains access to files outside its container.
@MainActor
enum PanelService {
    static func chooseInputFiles() -> [URL] {
        let panel = NSOpenPanel()
        panel.title = "Add Files"
        panel.message = "Choose files or folders to convert. LocalConvert can only read what you select here."
        panel.prompt = "Add"
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowedContentTypes = [.image, .audiovisualContent, .pdf, .folder]
        return panel.runModal() == .OK ? panel.urls : []
    }

    static func saveDestination(suggestedName: String, contentType: UTType?) -> URL? {
        let panel = NSSavePanel()
        panel.title = "Save Converted File"
        panel.nameFieldStringValue = suggestedName
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        if let contentType { panel.allowedContentTypes = [contentType] }
        return panel.runModal() == .OK ? panel.url : nil
    }

    static func chooseExportFolder() -> URL? {
        let panel = NSOpenPanel()
        panel.title = "Export All"
        panel.message = "Choose a folder for the converted files."
        panel.prompt = "Export Here"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        return panel.runModal() == .OK ? panel.url : nil
    }

    static func chooseMetadataFile(allowedTypes: [UTType]) -> URL? {
        let panel = NSOpenPanel()
        panel.title = "Inspect Metadata"
        panel.message = "Choose an image, PDF, Word, or document file to inspect its metadata on-device."
        panel.prompt = "Inspect"
        panel.allowsMultipleSelection = false
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = allowedTypes
        return panel.runModal() == .OK ? panel.url : nil
    }

    static func saveMetadataBackup(suggestedName: String) -> URL? {
        let panel = NSSavePanel()
        panel.title = "Save Metadata Backup"
        panel.message = "Choose a separate location to save the exact metadata snapshot (.lcmeta)."
        panel.nameFieldStringValue = suggestedName
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.allowedContentTypes = [MetadataBackup.contentType, .json]
        return panel.runModal() == .OK ? panel.url : nil
    }

    static func chooseMetadataBackup() -> URL? {
        let panel = NSOpenPanel()
        panel.title = "Choose Metadata Backup"
        panel.message = "Select a previously saved .lcmeta backup file to restore onto this file."
        panel.prompt = "Choose Backup"
        panel.allowsMultipleSelection = false
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [MetadataBackup.contentType, .json]
        return panel.runModal() == .OK ? panel.url : nil
    }
}
