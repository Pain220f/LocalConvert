import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// Holds the active file, read-only metadata report, and backup/restore state for the Metadata section.
@MainActor
@Observable
final class MetadataWorkspaceModel {
    struct Feedback: Equatable {
        let isError: Bool
        let message: String
        var inspectURL: URL? = nil
    }

    private(set) var report: MetadataReport?
    private(set) var isLoading = false
    private(set) var isSavingBackup = false
    private(set) var isStripping = false
    /// Optional toggle: include the file's original filesystem Creation Date in `.lcmeta` backups.
    var includeFileCreationDate = true
    /// Remembered in-session so restoring onto an edited file takes one click.
    private(set) var lastSavedBackup: (backup: MetadataBackup, url: URL)?
    var feedback: Feedback?
    var selectedCategory: MetadataCategory?
    var searchText = ""

    private var loadTask: Task<Void, Never>?

    var canBackupAndRestore: Bool {
        guard let report else { return false }
        return MetadataVaultService.backupKind(for: report.url, type: report.contentType) != nil
    }

    func chooseFile() {
        guard let url = PanelService.chooseMetadataFile(allowedTypes: MetadataReaderService.supportedOpenTypes) else { return }
        inspect(url)
    }

    func inspect(_ url: URL) {
        loadTask?.cancel()
        isLoading = true
        feedback = nil
        selectedCategory = nil
        searchText = ""
        loadTask = Task {
            let result = await MetadataReaderService.read(from: url)
            guard !Task.isCancelled else { return }
            report = result
            isLoading = false
        }
    }

    func saveBackup() {
        guard let report else { return }
        let baseName = report.url.deletingPathExtension().lastPathComponent
        guard let destination = PanelService.saveMetadataBackup(suggestedName: "\(baseName).\(MetadataBackup.fileExtension)") else {
            return
        }
        isSavingBackup = true
        feedback = nil
        let sourceURL = report.url
        let includeDates = includeFileCreationDate
        Task {
            do {
                let backup = try await MetadataVaultService.capture(from: sourceURL, includeFileDates: includeDates)
                try MetadataVaultService.save(backup, to: destination)
                lastSavedBackup = (backup, destination)
                let dateNote = backup.fileCreationDate != nil ? " (including Creation Date)" : ""
                feedback = Feedback(
                    isError: false,
                    message: "Saved metadata backup to “\(destination.lastPathComponent)”\(dateNote). Edit your file externally, then drop it here and click Restore Metadata."
                )
            } catch {
                feedback = Feedback(isError: true, message: error.localizedDescription)
            }
            isSavingBackup = false
        }
    }

    func stripMetadataLosslessly() {
        guard let report else { return }
        let baseName = report.url.deletingPathExtension().lastPathComponent
        let ext = report.url.pathExtension
        let suggested = ext.isEmpty ? "\(baseName)-clean" : "\(baseName)-clean.\(ext)"
        guard let destination = PanelService.saveDestination(
            suggestedName: suggested,
            contentType: report.contentType
        ) else { return }

        isStripping = true
        feedback = nil
        let sourceURL = report.url
        Task {
            do {
                let result = try await MetadataVaultService.stripMetadata(from: sourceURL, to: destination)
                let verificationSuffix = result.verification == .pixelIdentical ? " · Pixel-identical" : ""
                feedback = Feedback(
                    isError: false,
                    message: "Metadata stripped (\(result.fidelity.label)\(verificationSuffix) — zero compression) and saved to “\(result.outputURL.lastPathComponent)”.",
                    inspectURL: result.outputURL
                )
            } catch {
                feedback = Feedback(isError: true, message: error.localizedDescription)
            }
            isStripping = false
        }
    }

    func clear() {
        loadTask?.cancel()
        report = nil
        isLoading = false
        feedback = nil
        selectedCategory = nil
        searchText = ""
    }
}

/// Dedicated, minimalist section for viewing, backing up, and restoring exact file metadata.
struct MetadataWorkspaceView: View {
    @Bindable var model: MetadataWorkspaceModel
    @State private var isDropTargeted = false
    @State private var copiedAll = false
    @State private var showRestoreSheet = false

    var body: some View {
        Group {
            if model.isLoading {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("Reading metadata…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let report = model.report {
                inspectorContent(report)
            } else {
                emptyState
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay {
            if isDropTargeted, model.report != nil {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [8]))
                    .padding(10)
                    .allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard let first = urls.first else { return false }
            model.inspect(first)
            return true
        } isTargeted: { isDropTargeted = $0 }
        .sheet(isPresented: $showRestoreSheet) {
            if let report = model.report {
                MetadataRestoreSheetView(
                    targetReport: report,
                    lastSavedBackup: model.lastSavedBackup,
                    onRestoredFile: { restoredURL in
                        model.inspect(restoredURL)
                    }
                )
            }
        }
    }

    // MARK: - Empty state

    private var emptyState: some View {
        VStack(spacing: 16) {
            Image(systemName: "doc.text.magnifyingglass")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(isDropTargeted ? Color.accentColor : .secondary)
                .symbolEffect(.bounce, value: isDropTargeted)
            Text("Drop a file to inspect its metadata")
                .font(.title2.weight(.semibold))
            Button("Choose File…") { model.chooseFile() }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            Text("Images · PDF · Word (.docx, .doc) · RTF · ODT · Pages · Text")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: 480, maxHeight: 320)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            RoundedRectangle(cornerRadius: 20)
                .strokeBorder(isDropTargeted ? Color.accentColor : Color.secondary.opacity(0.3),
                              style: StrokeStyle(lineWidth: 1.5, dash: [8, 6]))
                .background(RoundedRectangle(cornerRadius: 20).fill(isDropTargeted ? Color.accentColor.opacity(0.06) : .clear))
                .frame(maxWidth: 580, maxHeight: 360)
        }
        .padding(32)
    }

    // MARK: - Loaded inspector

    private func inspectorContent(_ report: MetadataReport) -> some View {
        let visibleEntries = report.filteredEntries(category: model.selectedCategory, searchText: model.searchText)

        return VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                headerCard(report)

                if model.canBackupAndRestore {
                    vaultActionBar(report)
                }

                if let feedback = model.feedback {
                    feedbackBanner(feedback)
                }

                if !report.privacyEntries.isEmpty {
                    privacyBanner(count: report.privacyEntries.count)
                }

                if !report.warnings.isEmpty {
                    warningsBanner(report.warnings)
                }

                filterBar(report)
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 12)

            Divider()

            if visibleEntries.isEmpty {
                ContentUnavailableView(
                    "No matching metadata",
                    systemImage: "magnifyingglass",
                    description: Text("Try clearing the search query or choosing another category.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        if let category = model.selectedCategory {
                            MetadataGroupCard(title: category.rawValue, symbol: category.symbolName, entries: visibleEntries)
                        } else {
                            let grouped = Dictionary(grouping: visibleEntries, by: \.category)
                            ForEach(MetadataCategory.allCases) { category in
                                if let items = grouped[category], !items.isEmpty {
                                    MetadataGroupCard(title: category.rawValue, symbol: category.symbolName, entries: items)
                                }
                            }
                        }
                    }
                    .padding(20)
                }
            }
        }
    }

    private func headerCard(_ report: MetadataReport) -> some View {
        HStack(spacing: 14) {
            Image(nsImage: FileIconCache.icon(for: report.contentType ?? .data))
                .resizable()
                .frame(width: 40, height: 40)

            VStack(alignment: .leading, spacing: 3) {
                Text(report.fileName)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(report.url.path)
                Text("\(report.kindLabel) · \(ByteCount.format(report.byteCount)) · \(report.entries.count) tag(s)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help(ByteCount.exact(report.byteCount))
            }

            Spacer()

            HStack(spacing: 8) {
                Button {
                    copyToPasteboard(report.exportJSON())
                    copiedAll = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        copiedAll = false
                    }
                } label: {
                    Label(copiedAll ? "Copied JSON" : "Copy JSON", systemImage: copiedAll ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)

                Button { model.chooseFile() } label: {
                    Label("Open Another…", systemImage: "folder")
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)

                Button { model.clear() } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Close inspected file")
                .accessibilityLabel("Close inspected file")
            }
        }
        .padding(14)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.06)))
    }

    private func vaultActionBar(_ report: MetadataReport) -> some View {
        HStack(spacing: 10) {
            Button { model.saveBackup() } label: {
                Label(model.isSavingBackup ? "Saving…" : "Save Backup…", systemImage: "square.and.arrow.down")
            }
            .buttonStyle(.borderedProminent)
            .disabled(model.isSavingBackup || model.isStripping)
            .help("Save this file's exact metadata to a separate .lcmeta file so you can restore it after editing")

            Button { model.stripMetadataLosslessly() } label: {
                Label(model.isStripping ? "Stripping…" : "Strip Metadata…", systemImage: "location.slash")
            }
            .buttonStyle(.bordered)
            .disabled(model.isSavingBackup || model.isStripping)
            .help("Remove identifying metadata without compressing or losing any quality")

            Button { showRestoreSheet = true } label: {
                Label("Restore Metadata…", systemImage: "arrow.uturn.backward.circle")
            }
            .buttonStyle(.bordered)
            .disabled(model.isSavingBackup || model.isStripping)
            .help("Restore a previously saved .lcmeta backup onto this file")

            Spacer()

            Toggle("Include Creation Date", isOn: $model.includeFileCreationDate)
                .toggleStyle(.checkbox)
                .font(.callout)
                .help("Also record this file's original filesystem Creation Date inside the .lcmeta backup")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.06)))
    }

    private func feedbackBanner(_ feedback: MetadataWorkspaceModel.Feedback) -> some View {
        HStack(spacing: 10) {
            Image(systemName: feedback.isError ? "xmark.octagon.fill" : "checkmark.circle.fill")
                .foregroundStyle(feedback.isError ? .red : .green)
            Text(feedback.message)
                .font(.callout)
            Spacer()
            if let inspectURL = feedback.inspectURL {
                Button("Inspect Cleaned File") {
                    model.inspect(inspectURL)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            Button { model.feedback = nil } label: {
                Image(systemName: "xmark")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background((feedback.isError ? Color.red : Color.green).opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder((feedback.isError ? Color.red : Color.green).opacity(0.25)))
    }

    private func privacyBanner(count: Int) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.shield.fill")
                .foregroundStyle(.orange)
            Text("\(count) privacy-sensitive tag(s) detected (e.g. GPS location, author, company, or download origin).")
                .font(.callout)
            Spacer()
            Button(model.selectedCategory == .privacy ? "Show All" : "Show Privacy Tags") {
                model.selectedCategory = model.selectedCategory == .privacy ? nil : .privacy
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.orange.opacity(0.25)))
    }

    private func warningsBanner(_ warnings: [String]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(warnings, id: \.self) { warning in
                Label(warning, systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }

    private func filterBar(_ report: MetadataReport) -> some View {
        HStack(spacing: 12) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Filter tags or values…", text: $model.searchText)
                    .textFieldStyle(.plain)
                if !model.searchText.isEmpty {
                    Button { model.searchText = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.08)))
            .frame(width: 240)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    FilterChip(
                        title: "All",
                        count: report.entries.count,
                        isSelected: model.selectedCategory == nil,
                        tint: .accentColor
                    ) {
                        model.selectedCategory = nil
                    }
                    ForEach(report.availableCategories) { category in
                        FilterChip(
                            title: category.rawValue,
                            count: report.count(for: category),
                            isSelected: model.selectedCategory == category,
                            tint: category == .privacy ? .orange : .accentColor
                        ) {
                            model.selectedCategory = model.selectedCategory == category ? nil : category
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Components

private struct FilterChip: View {
    let title: String
    let count: Int
    let isSelected: Bool
    let tint: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Text(title)
                Text("\(count)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(isSelected ? .primary : .secondary)
            }
            .font(.caption.weight(isSelected ? .semibold : .regular))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(isSelected ? tint.opacity(0.18) : Color(nsColor: .controlBackgroundColor), in: Capsule())
            .overlay(Capsule().strokeBorder(isSelected ? tint.opacity(0.55) : Color.primary.opacity(0.08)))
        }
        .buttonStyle(.plain)
    }
}

private struct MetadataGroupCard: View {
    let title: String
    let symbol: String
    let entries: [MetadataEntry]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Label(title, systemImage: symbol)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(entries.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            Divider()

            VStack(spacing: 0) {
                ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                    MetadataEntryRow(entry: entry)
                    if index < entries.count - 1 {
                        Divider().padding(.leading, 14)
                    }
                }
            }
        }
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.06)))
    }
}

private struct MetadataEntryRow: View {
    let entry: MetadataEntry
    @State private var isHovering = false
    @State private var copied = false

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            HStack(spacing: 6) {
                if entry.isPrivacySensitive {
                    Circle()
                        .fill(Color.orange)
                        .frame(width: 6, height: 6)
                        .help("Privacy-sensitive metadata")
                }
                Text(entry.key)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.secondary)
                    .help(entry.rawKey)
            }
            .frame(width: 230, alignment: .leading)

            Text(entry.value)
                .font(.callout.monospacedDigit())
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                copyToPasteboard(entry.value)
                copied = true
                Task {
                    try? await Task.sleep(for: .seconds(1.2))
                    copied = false
                }
            } label: {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.caption)
                    .foregroundStyle(copied ? .green : .secondary)
            }
            .buttonStyle(.plain)
            .opacity(isHovering || copied ? 1 : 0)
            .help("Copy value")
            .accessibilityLabel("Copy \(entry.key)")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
    }
}

@MainActor
private func copyToPasteboard(_ text: String) {
    let pasteboard = NSPasteboard.general
    pasteboard.clearContents()
    pasteboard.setString(text, forType: .string)
}
