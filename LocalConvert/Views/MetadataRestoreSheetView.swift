import SwiftUI
import UniformTypeIdentifiers

/// Sheet for restoring a saved `.lcmeta` metadata backup onto the currently inspected (edited) file.
struct MetadataRestoreSheetView: View {
    let targetReport: MetadataReport
    let lastSavedBackup: (backup: MetadataBackup, url: URL)?
    let onRestoredFile: (URL) -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var loadedBackup: MetadataBackup?
    @State private var backupURL: URL?
    @State private var options = MetadataRestoreOptions()
    @State private var showOnlyChanges = true
    @State private var isDropTargeted = false
    @State private var isWorking = false
    @State private var errorMessage: String?
    @State private var restoreResult: MetadataRestoreResult?

    private var targetKind: MetadataBackupKind? {
        MetadataVaultService.backupKind(for: targetReport.url, type: targetReport.contentType)
    }

    private var diffRows: [MetadataDiffRow] {
        guard let loadedBackup else { return [] }
        let all = MetadataVaultService.previewDiff(current: targetReport, backup: loadedBackup)
        return showOnlyChanges ? all.filter { $0.change != .same } : all
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header

            if let result = restoreResult {
                successView(result)
            } else {
                backupPickerSection
                if let errorMessage {
                    errorBanner(errorMessage)
                }
                if let backup = loadedBackup {
                    optionsSection(backup)
                    diffPreviewSection
                } else {
                    Spacer(minLength: 0)
                }
                footerBar
            }
        }
        .padding(20)
        .frame(minWidth: 720, idealWidth: 780, minHeight: 540, idealHeight: 620)
        .dropDestination(for: URL.self) { urls, _ in
            guard let first = urls.first else { return false }
            loadBackup(from: first)
            return true
        } isTargeted: { isDropTargeted = $0 }
    }

    // MARK: - Header

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Restore Metadata")
                    .font(.title2.weight(.semibold))
                Text("Target file: \(targetReport.fileName) · \(targetReport.kindLabel)")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            Button("Close") { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
    }

    // MARK: - Backup picker

    private var backupPickerSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let backup = loadedBackup {
                HStack(spacing: 12) {
                    Image(systemName: "externaldrive.badge.checkmark")
                        .font(.title2)
                        .foregroundStyle(.green)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(backupURL?.lastPathComponent ?? "\(backup.sourceFileName).lcmeta")
                            .font(.headline)
                        Text("From \(backup.sourceFileName) · \(backup.displayTags.count) tag(s) · saved \(backup.capturedAt.formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Choose Another…") { chooseBackupFromPanel() }
                        .buttonStyle(.bordered)
                }
                .padding(12)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.08)))
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "arrow.down.doc")
                        .font(.system(size: 28, weight: .light))
                        .foregroundStyle(isDropTargeted ? Color.accentColor : .secondary)
                    Text("Drop a saved .lcmeta backup file here")
                        .font(.headline)
                    HStack(spacing: 10) {
                        Button("Choose Backup File…") { chooseBackupFromPanel() }
                            .buttonStyle(.borderedProminent)
                        if let last = lastSavedBackup, last.backup.kind == targetKind {
                            Button("Use last saved: \(last.url.lastPathComponent)") {
                                applyLoadedBackup(last.backup, url: last.url)
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
                .background {
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(isDropTargeted ? Color.accentColor : Color.secondary.opacity(0.3),
                                      style: StrokeStyle(lineWidth: 1.5, dash: [7, 5]))
                        .background(RoundedRectangle(cornerRadius: 12).fill(isDropTargeted ? Color.accentColor.opacity(0.06) : Color.clear))
                }
            }
        }
    }

    // MARK: - Options

    private func optionsSection(_ backup: MetadataBackup) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let originalCreation = backup.fileCreationDate {
                Toggle(isOn: $options.restoreFileCreationDate) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Restore original Creation Date")
                        Text("Sets the file's Creation Date back to \(originalCreation.formatted(date: .abbreviated, time: .standard)).")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            } else {
                Toggle(isOn: .constant(false)) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Restore original Creation Date")
                        Text("This backup did not include a filesystem Creation Date.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .disabled(true)
            }

            if backup.kind == .image {
                Toggle(isOn: $options.preserveEditedOrientationAndDimensions) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Keep edited image orientation & dimensions")
                        Text("Recommended if you cropped or rotated the image externally.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.06)))
    }

    // MARK: - Preview diff

    private var diffPreviewSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Tags to Restore")
                    .font(.headline)
                Spacer()
                Toggle("Show only differences", isOn: $showOnlyChanges)
                    .toggleStyle(.checkbox)
            }
            if diffRows.isEmpty {
                ContentUnavailableView(
                    "Metadata already matches",
                    systemImage: "checkmark.circle",
                    description: Text("No tag differences were detected between the current file and this backup.")
                )
                .frame(minHeight: 150)
            } else {
                Table(diffRows) {
                    TableColumn("Tag") { row in
                        Text(row.key).foregroundStyle(color(for: row.change))
                    }
                    .width(min: 150, ideal: 210)
                    TableColumn("Current File") { row in
                        Text(row.before ?? "—").textSelection(.enabled)
                    }
                    TableColumn("Restored From Backup") { row in
                        Text(row.after ?? "—").textSelection(.enabled)
                    }
                }
                .frame(minHeight: 170)
            }
        }
    }

    // MARK: - Footer

    private var footerBar: some View {
        HStack {
            Text("Saves via Save Panel — choose a new copy or replace the edited file atomically.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            if isWorking {
                ProgressView().controlSize(.small)
                Text("Restoring…").font(.callout).foregroundStyle(.secondary)
            }
            Button("Restore & Save…") { performRestore() }
                .buttonStyle(.borderedProminent)
                .disabled(loadedBackup == nil || isWorking || errorMessage != nil)
        }
    }

    // MARK: - Success state

    private func successView(_ result: MetadataRestoreResult) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "checkmark.seal.fill")
                    .font(.system(size: 36))
                    .foregroundStyle(.green)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Metadata Restored")
                        .font(.title3.weight(.semibold))
                    Text(result.outputURL.lastPathComponent)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                FidelityBadge(fidelity: result.fidelity)
                VerificationLabel(result: result.verification)
            }
            .padding(14)
            .background(Color.green.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.green.opacity(0.25)))

            VStack(alignment: .leading, spacing: 6) {
                ForEach(result.notes, id: \.self) { note in
                    Label(note, systemImage: "info.circle")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 4)

            Spacer()

            HStack {
                Spacer()
                Button("Done") { dismiss() }
                Button("Inspect Restored File") {
                    onRestoredFile(result.outputURL)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }

    private func errorBanner(_ message: String) -> some View {
        Label(message, systemImage: "xmark.octagon.fill")
            .font(.callout)
            .foregroundStyle(.red)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }

    private func color(for change: MetadataDiffRow.Change) -> Color {
        switch change {
        case .same: .primary
        case .changed: .orange
        case .added: .green
        case .removed: .red
        }
    }

    // MARK: - Actions

    private func chooseBackupFromPanel() {
        guard let url = PanelService.chooseMetadataBackup() else { return }
        loadBackup(from: url)
    }

    private func loadBackup(from url: URL) {
        errorMessage = nil
        isWorking = true
        Task {
            do {
                let backup = try await MetadataVaultService.load(from: url)
                applyLoadedBackup(backup, url: url)
            } catch {
                loadedBackup = nil
                backupURL = nil
                errorMessage = error.localizedDescription
            }
            isWorking = false
        }
    }

    private func applyLoadedBackup(_ backup: MetadataBackup, url: URL) {
        backupURL = url
        loadedBackup = backup
        if let targetKind, backup.kind != targetKind {
            errorMessage = MetadataVaultError.incompatibleKind(backup: backup.kind, target: targetKind).localizedDescription
        } else {
            errorMessage = nil
        }
        options.restoreFileCreationDate = backup.fileCreationDate != nil
    }

    private func performRestore() {
        guard let backup = loadedBackup else { return }
        let suggested = targetReport.url.lastPathComponent
        guard let destination = PanelService.saveDestination(
            suggestedName: suggested,
            contentType: targetReport.contentType
        ) else { return }

        errorMessage = nil
        isWorking = true
        let activeOptions = options
        let editedURL = targetReport.url
        Task {
            do {
                let result = try await MetadataVaultService.restore(
                    backup,
                    onto: editedURL,
                    to: destination,
                    options: activeOptions
                )
                restoreResult = result
            } catch {
                errorMessage = error.localizedDescription
            }
            isWorking = false
        }
    }
}
