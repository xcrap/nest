import SwiftUI

public struct RuntimePathsView: View {
    @EnvironmentObject private var store: SiteStore
    @EnvironmentObject private var documents: ConfigDocumentStore
    @Environment(\.workspaceLayout) private var layout
    @State private var validationIssues: [String] = []
    @State private var feedback: String?
    @State private var detecting = false

    public init() {}

    /// Edits and detection results survive tab switches and are covered by the quit check.
    private var paths: Binding<RuntimePaths> {
        Binding(
            get: { documents.runtimePathsDraft ?? store.settings.runtimePaths },
            set: {
                documents.runtimePathsDraft = $0
                validationIssues = []
                feedback = nil
            }
        )
    }

    private var hasUnsavedChanges: Bool {
        documents.hasUnsavedRuntimePaths(comparedTo: store.settings.runtimePaths)
    }

    public var body: some View {
        let optionalIssues = paths.wrappedValue.optionalIssues()
        ScrollViewReader { reader in
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        WorkspaceSettingsGroup("FrankenPHP") {
                            VStack(spacing: 10) {
                                RuntimePathRow("Binary", section: "FrankenPHP", path: paths.frankenphpBinary)
                                RuntimePathRow("php.ini", section: "FrankenPHP", path: paths.phpIniPath)
                                RuntimePathRow("Log file", section: "FrankenPHP", path: paths.frankenphpLog)
                            }
                            .padding(.top, 14)
                        }

                        WorkspaceSettingsGroup("MariaDB") {
                            VStack(spacing: 10) {
                                RuntimePathRow("Server (mariadbd)", section: "MariaDB", path: paths.mariadbServer)
                                RuntimePathRow("Client (mariadb)", section: "MariaDB", path: paths.mariadbClient)
                                RuntimePathRow("mysqldump", section: "MariaDB", path: paths.mysqldump)
                                RuntimePathRow("Log file", section: "MariaDB", path: paths.mariadbLog)
                            }
                            .padding(.top, 14)
                        }

                        WorkspaceSettingsGroup("Cloudflared") {
                            VStack(spacing: 10) {
                                RuntimePathRow("Binary", section: "Cloudflared", path: paths.cloudflaredBinary)
                                RuntimePathRow("Log file", section: "Cloudflared", path: paths.cloudflaredLog)
                            }
                            .padding(.top, 14)
                        }
                        if !validationIssues.isEmpty || !optionalIssues.isEmpty {
                            WorkspacePathIssues(required: validationIssues, optional: optionalIssues)
                                .id("issues")
                        }
                    }
                    .disabled(detecting)
                    .padding(.horizontal, layout.inset)
                    .padding(.vertical, layout.short ? 16 : 22)
                }
                .onChange(of: validationIssues) {
                    if !validationIssues.isEmpty { reader.scrollTo("issues", anchor: .top) }
                }
                footer(reader: reader)
            }
        }
        .background(Color.workspaceSurface)
    }

    private func footer(reader: ScrollViewProxy) -> some View {
        HStack(spacing: 9) {
            Group {
                if detecting {
                    ProgressView().controlSize(.small).accessibilityLabel("Detecting paths")
                } else if !validationIssues.isEmpty {
                    Button("Review issues") { reader.scrollTo("issues", anchor: .top) }
                        .buttonStyle(.link)
                } else if let feedback {
                    Label(feedback, systemImage: "checkmark.circle")
                        .foregroundStyle(Color.workspaceGreen)
                } else if hasUnsavedChanges {
                    Text("Unsaved changes").foregroundStyle(Color.workspaceSecondary)
                }
            }
            .font(.system(size: 13))
            Spacer(minLength: 0)
            HStack(spacing: 8) {
                if hasUnsavedChanges {
                    Button("Revert") {
                        documents.runtimePathsDraft = nil
                        validationIssues = []
                        feedback = nil
                    }
                    .help("Discard unsaved path changes")
                }
                Button("Validate") {
                    validationIssues = paths.wrappedValue.validate()
                    feedback = validationIssues.isEmpty ? "Valid" : nil
                }
                Button("Auto-Detect", systemImage: "sparkle.magnifyingglass", action: detect)
                    .help("Detect paths for all services")
                Button("Save", action: save)
                    .buttonStyle(WorkspaceButtonStyle(primary: true))
                    .keyboardShortcut("s", modifiers: .command)
            }
            .buttonStyle(WorkspaceButtonStyle())
            .fixedSize()
            .disabled(detecting)
        }
        .padding(.horizontal, layout.inset)
        .padding(.vertical, 9)
        .frame(minHeight: layout.footerHeight)
        .overlay(alignment: .top) { Color.workspaceLine.frame(height: 1) }
        .task(id: feedback) {
            guard feedback != nil else { return }
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { feedback = nil }
        }
    }

    private func detect() {
        detecting = true
        let draft = paths
        Task {
            // Detection launches FrankenPHP to find php.ini. Do not overwrite newer edits.
            let previous = draft.wrappedValue
            let detectedPaths = await BlockingWork.run(qos: .userInitiated) { RuntimePaths.detectDefaults() }
            detecting = false
            guard draft.wrappedValue == previous else { return }
            let merged = previous.mergingDetected(detectedPaths)
            draft.wrappedValue = merged
            feedback = merged == detectedPaths ? "Detected" : "Detected • working paths of your own were kept"
        }
    }

    private func save() {
        let current = paths.wrappedValue
        validationIssues = current.validate()
        feedback = nil
        guard validationIssues.isEmpty else { return }

        // Keep the in-memory settings identical to disk if the save fails.
        let previous = store.settings.runtimePaths
        store.settings.runtimePaths = current
        guard store.saveSettings() else {
            store.settings.runtimePaths = previous
            validationIssues = [store.saveError(.settings) ?? "Could not save settings."]
            return
        }
        documents.runtimePathsDraft = nil
        feedback = "Saved"
    }
}

private struct RuntimePathRow: View {
    @Environment(\.workspaceLayout) private var layout
    @FocusState private var focused: Bool
    let label: String
    let section: String
    @Binding var path: String

    init(_ label: String, section: String, path: Binding<String>) {
        self.label = label
        self.section = section
        self._path = path
    }

    var body: some View {
        HStack(spacing: 10) {
            Text(label)
                .font(.system(size: 13, weight: .medium))
                .frame(width: layout.compact ? 119 : 146, alignment: .leading)
                .accessibilityHidden(true)
            HStack(spacing: 6) {
                TextField("\(section) \(label) path", text: $path, prompt: Text("Choose a file"))
                    .labelsHidden()
                    .textFieldStyle(.plain)
                    .font(.system(size: 13, design: .monospaced))
                    .focused($focused)
                    .help(path)
                WorkspaceIconButton(title: "Browse for \(section) \(label)", icon: "folder", action: browse)
            }
            .padding(.leading, 11)
            .padding(.trailing, 4)
            .frame(height: 36)
            .background(Color.workspaceControl.opacity(0.65), in: .rect(cornerRadius: 9))
            .overlay {
                RoundedRectangle(cornerRadius: 9)
                    .strokeBorder(focused ? Color.workspaceAccent : .workspaceLine, lineWidth: focused ? 2 : 1)
                    .allowsHitTesting(false)
            }
        }
    }

    private func browse() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.message = "Choose the \(section) \(label)"
        if panel.runModal() == .OK, let url = panel.url {
            path = url.path
        }
    }
}
