import AppKit
import SwiftUI

struct StorageRecoveryRow: View {
    @EnvironmentObject private var store: SiteStore
    @EnvironmentObject private var processController: ProcessController
    let file: StoreFile
    @State private var replacement: URL?
    @State private var confirm = false
    @State private var message: String?

    private var needsRecovery: Bool {
        store.skippedRecords[file] != nil || store.unreadableFiles.contains(file)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: needsRecovery ? "exclamationmark.triangle.fill" : "externaldrive")
                    .foregroundStyle(needsRecovery ? Color.orange : .workspaceSecondary)
                    .accessibilityHidden(true)
                Text(file.fileName)
                    .font(.system(size: 14, weight: .medium))
                    .textSelection(.enabled)
                Spacer(minLength: 0)
                if let backup = store.storageBackups[file] {
                    Button("Reveal Backup", systemImage: "folder") {
                        NSWorkspace.shared.activateFileViewerSelecting([backup])
                    }
                    .buttonStyle(WorkspaceButtonStyle())
                    .help(backup.path)
                }
            }
            if let indices = store.skippedRecords[file] {
                let label = indices.count == 1 ? "Skipped record" : "Skipped records"
                Text("\(label) \(indices.map(String.init).joined(separator: ", ")). Counting starts at 1.")
                    .foregroundStyle(Color.workspaceSecondary)
                    .textSelection(.enabled)
            } else if store.unreadableFiles.contains(file) {
                Text("Nest could not read this file. Repair or replace it before applying changes.")
                    .foregroundStyle(Color.workspaceSecondary)
            }
            if file != .settings && needsRecovery {
                HStack(spacing: 8) {
                    Button("Restore from File…", action: selectReplacement)
                    if store.skippedRecords[file] != nil {
                        Button("Keep Readable Records…") {
                            replacement = nil
                            confirm = true
                        }
                    }
                }
                .buttonStyle(WorkspaceButtonStyle())
            }
            if let message { Text(message).foregroundStyle(.red).textSelection(.enabled) }
        }
        .font(.system(size: 13))
        .fixedSize(horizontal: false, vertical: true)
        .padding(.bottom, 14)
        .overlay(alignment: .bottom) { Color.workspaceLine.frame(height: 1) }
        .alert("Replace \(file.fileName)?", isPresented: $confirm) {
            Button("Cancel", role: .cancel) {}
            Button("Replace", role: .destructive) {
                do {
                    try store.recoverRecords(file, from: replacement, projectInUse: processController.projectInUse)
                    message = nil
                } catch { message = error.localizedDescription }
            }
        } message: {
            Text((replacement.map { "Use all records from \($0.lastPathComponent)." }
                  ?? "Keep only the readable records. Skipped records will be removed.") +
                 " Nest will keep the original backup. Changes to routes can trigger a sync.")
        }
    }

    private func selectReplacement() {
        let panel = NSOpenPanel()
        panel.directoryURL = store.storageBackups[file]?.deletingLastPathComponent()
        if panel.runModal() == .OK, let url = panel.url {
            replacement = url
            confirm = true
        }
    }
}
