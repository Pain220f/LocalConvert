import AppKit
import SwiftUI

@main
struct LocalConvertApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var queue = ConversionQueueManager()
    @State private var metadataModel = MetadataWorkspaceModel()
    @State private var section: AppSection = .convert

    var body: some Scene {
        Window("LocalConvert", id: "main") {
            ContentView(queue: queue, metadataModel: metadataModel, section: $section)
                .frame(minWidth: 860, minHeight: 520)
        }
        .defaultSize(width: 1100, height: 680)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button(section == .metadata ? "Inspect File Metadata…" : "Add Files…") {
                    if section == .metadata {
                        metadataModel.chooseFile()
                    } else {
                        queue.addFromOpenPanel()
                    }
                }
                .keyboardShortcut("o")
            }
            CommandGroup(after: .toolbar) {
                Button("Convert & Compress") { section = .convert }
                    .keyboardShortcut("1", modifiers: .command)
                Button("Metadata Inspector") { section = .metadata }
                    .keyboardShortcut("2", modifiers: .command)
                Divider()
            }
            CommandMenu("Convert") {
                Button("Convert All") { queue.convertAll() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!queue.canConvert)
                Button("Cancel All") { queue.cancelAll() }
                    .keyboardShortcut(".", modifiers: .command)
                    .disabled(!queue.isRunning)
                Divider()
                Button("Combine Images into PDF") { queue.combineImagesIntoPDF() }
                    .disabled(queue.imageJobs.isEmpty)
                Button("Export All…") { Task { await queue.exportAll() } }
                    .keyboardShortcut("e", modifiers: [.command, .shift])
                    .disabled(queue.completedJobs.isEmpty)
                Divider()
                Toggle("Strip Metadata (EXIF / GPS)", isOn: $queue.stripMetadata)
            }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Remove scratch files left behind by instances that are no longer running (e.g. a crash),
        // without touching another live instance's work.
        FileStorageService.purgeStaleSessions()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) {
        FileStorageService.removeOwnSessions()
    }
}
