import SwiftUI

public struct ConfigPreviewView: View {
    @EnvironmentObject private var store: SiteStore
    @EnvironmentObject private var documents: ConfigDocumentStore
    /// Read only when saving; observing the controller would re-render the editor on every
    /// service status change.
    @Environment(\.actionProcessController) private var processController
    @Environment(\.workspaceLayout) private var layout
    @State private var selectedConfig: ConfigFile = .caddyfile
    @State private var confirmDiscard = false
    /// Set while asking whether a backup may replace unsaved edits.
    @State private var backupToRestore: Backup?
    /// The php.ini FrankenPHP reads, when it isn't the one shown.
    @State private var loadedPHPIni: String?

    private enum Backup { case previous, first }

    enum ConfigFile: String, CaseIterable, Identifiable {
        case caddyfile = "Caddyfile", cloudflared = "cloudflared", security = "security.conf"
        case snippet = "php-app", overrides = "Overrides", php = "php.ini", database = "MariaDB"
        var id: String { rawValue }
        var generated: Bool { self == .caddyfile || self == .cloudflared }
    }
    public init() {}
    private var path: String {
        if let directory = AppSettings.reviewDirectory {
            if selectedConfig == .database { return directory + "/my.cnf" }
            if selectedConfig == .php { return directory + "/php.ini" }
        }
        switch selectedConfig {
        case .caddyfile: return store.settings.caddyConfigDirectory + "/Caddyfile"
        case .cloudflared: return store.settings.cloudflareSettings.configPath
        case .security: return store.settings.caddyConfigDirectory + "/security.conf"
        case .snippet: return store.settings.caddyConfigDirectory + "/snippets/php-app"
        case .overrides: return store.settings.caddyConfigDirectory + "/overrides/custom.caddy"
        case .php: return store.settings.runtimePaths.phpIniPath.isEmpty ? "/opt/homebrew/etc/php.ini" : store.settings.runtimePaths.phpIniPath
        case .database: return "/opt/homebrew/etc/my.cnf"
        }
    }
    private var dirty: Bool { documents.drafts[path]?.dirty ?? false }
    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Menu {
                    Picker("Configuration file", selection: $selectedConfig) {
                        ForEach(ConfigFile.allCases) { Text($0.rawValue).tag($0) }
                    }.pickerStyle(.inline)
                } label: {
                    Label(selectedConfig.rawValue, systemImage: "doc.text")
                        .font(.system(size: 15, weight: .semibold))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityLabel("Configuration file")
                .accessibilityValue(selectedConfig.rawValue)
                .disabled(documents.busy)
                if dirty { Text("Unsaved changes").font(.callout).foregroundStyle(.orange) }
                Spacer(minLength: 0)
                WorkspaceMenu(title: "Recovery") {
                    let previous = ConfigurationService.backupPath(for: path)
                    let first = ConfigurationService.firstBackupPath(for: path)
                    let backups = [first, previous].filter { FileManager.default.fileExists(atPath: $0) }
                    if !selectedConfig.generated {
                        Button("Restore Previous Version") { restore(.previous) }
                            .disabled(!backups.contains(previous))
                        Button("Restore First Backup") { restore(.first) }
                            .disabled(!backups.contains(first))
                    }
                    Button("Show Backups in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting(backups.map { URL(fileURLWithPath: $0) })
                    }
                    .disabled(backups.isEmpty)
                    if !selectedConfig.generated {
                        Divider()
                        Button("Discard & Reload", role: .destructive) { confirmDiscard = true }
                    }
                }
                .disabled(documents.busy)
                if !selectedConfig.generated {
                    Button(selectedConfig == .php || selectedConfig == .database ? "Save" : "Save & Apply", action: save)
                        .buttonStyle(WorkspaceButtonStyle(primary: true))
                        .keyboardShortcut("s", modifiers: .command)
                        .disabled(documents.busy || documents.drafts[path] == nil || AppSettings.reviewDirectory != nil)
                }
            }
            .frame(minHeight: 35)
            WorkspaceFilePath(path: path)
            if selectedConfig.generated {
                Text(selectedConfig == .caddyfile
                     ? "Edit Sites and Projects to change these routes. Use Overrides for custom Caddy configuration."
                     : "Edit Tunnels to change the routes in this file.")
                    .foregroundStyle(Color.workspaceSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            phpIniNotice
            if let error = documents.error(for: path) {
                WorkspaceFormNotice(message: error, isError: true)
            }
            if let message = documents.message(for: path) {
                Text(message).foregroundStyle(Color.workspaceSecondary).textSelection(.enabled)
            }
            editor.workspaceEditor()
        }
        .padding(.horizontal, layout.inset)
        .padding(.top, layout.short ? 10 : 18)
        .padding(.bottom, layout.inset)
        .task(id: path) { showCurrentFile() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in showCurrentFile() }
        .task(id: selectedConfig) {
            guard selectedConfig == .php, AppSettings.reviewDirectory == nil else { return }
            let binary = store.settings.runtimePaths.frankenphpBinary
            let loaded = await BlockingWork.run { RuntimePaths.loadedPHPIniPath(frankenphpBinary: binary) }
            if !Task.isCancelled { loadedPHPIni = loaded }
        }
        .alert("Replace unsaved changes?", isPresented: Binding(get: { backupToRestore != nil }, set: { if !$0 { backupToRestore = nil } }),
               presenting: backupToRestore) { backup in
            Button("Replace", role: .destructive) { documents.restoreBackup(path: path, first: backup == .first) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("The backup replaces what you typed in the editor. The file itself changes only when you save.")
        }
        .alert("Discard unsaved changes?", isPresented: $confirmDiscard) {
            Button("Discard & Reload", role: .destructive) { documents.discard(path: path) }
            Button("Cancel", role: .cancel) {}
        }
    }

    @ViewBuilder private var phpIniNotice: some View {
        if selectedConfig == .php, let loadedPHPIni, loadedPHPIni != path {
            HStack(spacing: 12) {
                WorkspaceFormNotice(message: "FrankenPHP doesn’t read this file. It now loads \(loadedPHPIni).", isError: false)
                Button("Edit That File") {
                    let previous = store.settings.runtimePaths
                    store.settings.runtimePaths.phpIniPath = loadedPHPIni
                    if !store.saveSettings() { store.settings.runtimePaths = previous }
                }
                .buttonStyle(WorkspaceButtonStyle())
                .disabled(dirty || documents.busy)
                .help(dirty ? "Save or discard your changes first." : "Use this path for php.ini from now on.")
            }
        }
    }

    @ViewBuilder private var editor: some View {
        if selectedConfig.generated {
            ScrollView([.vertical, .horizontal]) {
                Text(documents.drafts[path]?.content ?? "")
                    .font(.system(size: 12, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(16)
            }
        } else {
            ConfigTextEditor(
                text: Binding(get: { documents.drafts[path]?.content ?? "" }, set: { documents.edit(path: path, content: $0) }),
                isEditable: !documents.busy && documents.drafts[path] != nil && AppSettings.reviewDirectory == nil,
                accessibilityLabel: "\(selectedConfig.rawValue) configuration editor"
            )
            .id(path) // Keep a separate undo history for each file.
        }
    }

    private func showCurrentFile() {
        if selectedConfig.generated { documents.discard(path: path) }
        else { documents.load(path: path) }
    }

    private func restore(_ backup: Backup) {
        if dirty { backupToRestore = backup }
        else { documents.restoreBackup(path: path, first: backup == .first) }
    }

    private func save() {
        let target = path
        guard let draft = documents.drafts[target] else { return }
        let baseline = ConfigurationService.Baseline(draft.existed ? draft.baseline : nil)
        let config = selectedConfig
        let settings = store.settings
        Task {
            await documents.save(path: target) { content in
                if config == .security || config == .snippet || config == .overrides {
                    let running = await processController?.checkCaddyRunning() ?? false
                    return try await ConfigurationService.shared.saveCaddySupport(content: content, path: target, settings: settings, running: running, baseline: baseline)
                }
                try await ConfigurationService.shared.save(content: content, path: target, baseline: baseline)
                return "Saved • restart \(config == .php ? "FrankenPHP" : "MariaDB") to apply."
            }
        }
    }
}
