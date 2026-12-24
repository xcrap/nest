import SwiftUI
import UniformTypeIdentifiers

public struct CloudflareView: View {
    @EnvironmentObject private var store: SiteStore
    @EnvironmentObject private var processController: ProcessController
    @EnvironmentObject private var documents: ConfigDocumentStore

    @Environment(\.workspaceLayout) private var layout
    @State private var statusMessage: String?
    @State private var exportSettings = false
    @State private var importSettings = false
    @State private var showAdvancedSettings = false

    public init() {}

    /// Edits live in the shared document store until saved, so they survive tab switches.
    private var draft: Binding<CloudflareSettings> {
        Binding(
            get: { documents.cloudflareDraft ?? store.settings.cloudflareSettings },
            set: { documents.cloudflareDraft = $0 }
        )
    }

    private var cloudflareSettings: CloudflareSettings { draft.wrappedValue }

    private var hasUnsavedChanges: Bool {
        guard let pending = documents.cloudflareDraft else { return false }
        return NestValidation.normalizedCloudflareSettings(pending) != store.settings.cloudflareSettings
    }

    public var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: layout.short ? 16 : 22) {
                    service
                    Color.workspaceLine.frame(height: 1)
                    connection
                    validation
                }
                .padding(.horizontal, layout.inset)
                .padding(.vertical, layout.short ? 16 : 24)
            }
            .scrollBounceBehavior(.basedOnSize)
            footer
        }
        .font(.system(size: 13))
        .background(Color.workspaceSurface)
        // Export what is saved, never a half-edited draft; the menu says so when they differ.
        .fileExporter(
            isPresented: $exportSettings,
            document: CloudflareSettingsDocument(settings: store.settings.cloudflareSettings),
            contentType: .json,
            defaultFilename: "nest-cloudflare-settings"
        ) { result in
            handleSettingsExport(result)
        }
        .fileImporter(isPresented: $importSettings, allowedContentTypes: [.json]) { result in
            handleSettingsImport(result)
        }
        .alert("Cloudflare Status", isPresented: .init(get: { statusMessage != nil }, set: { if !$0 { statusMessage = nil } })) {
            Button("OK") { statusMessage = nil }
        } message: {
            Text(statusMessage ?? "")
        }
        .onAppear {
            processController.refreshStatusSnapshot(settings: store.settings, projects: store.appProjects)
        }
    }

    private var service: some View {
        VStack(alignment: .leading, spacing: 10) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    serviceTitle
                    Spacer(minLength: 0)
                    serviceActions
                }
                .fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: 12) {
                    serviceTitle
                    serviceActions
                }
            }
            Text("Nest compares saved routes with Cloudflare and asks you to review replacements and removals. Sync creates missing DNS records and preserves existing records and WARP settings.")
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(Color.workspaceSecondary)
            serviceFeedback
        }
    }

    private var serviceTitle: some View {
        HStack(spacing: 9) {
            Text("Tunnel service")
                .font(.system(size: 14, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            WorkspaceStatusDot(running: processController.cloudflaredRunning)
            Text(processController.cloudflaredRunning ? "Running" : "Stopped")
                .foregroundStyle(processController.cloudflaredRunning ? Color.workspaceGreen : .workspaceSecondary)
        }
        .fixedSize()
    }

    private var serviceActions: some View {
        HStack(spacing: 8) {
            Button("Preview Sync…") { processController.previewTunnels(store: store) }
                .disabled(hasUnsavedChanges || !store.settings.cloudflareSettings.hasAPIConfiguration)
                .help("Compare saved routes with Cloudflare. Save settings first.")
            Button("Sync Now") {
                guard persistSettings() else { return }
                syncTunnelConfig()
            }
            .disabled(AppSettings.reviewDirectory != nil)
            Button(processController.cloudflaredRunning ? "Stop" : "Start") {
                // Stopping never depends on the settings form being savable.
                if processController.cloudflaredRunning {
                    processController.stopCloudflared()
                } else {
                    guard persistSettings() else { return }
                    processController.startCloudflared(store: store)
                }
            }
            .disabled(AppSettings.reviewDirectory != nil)
        }
        .buttonStyle(WorkspaceButtonStyle())
        .disabled(processController.isServiceBusy("Cloudflared"))
        .fixedSize()
    }

    private var serviceFeedback: some View {
        let state = processController.tunnelApplyState
        let error = processController.cloudflaredError
        return VStack(alignment: .leading, spacing: 8) {
            if case .failed(let reason) = state {
                Label(state.label, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
                if let error, !error.isEmpty, error != reason {
                    Text(error).foregroundStyle(.red)
                }
            } else {
                Text(state.label).foregroundStyle(Color.workspaceSecondary)
                if let error, !error.isEmpty {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .textSelection(.enabled)
    }

    private var connection: some View {
        VStack(alignment: .leading, spacing: layout.short ? 12 : 16) {
            HStack(spacing: 16) {
                Text("Connection")
                    .font(.system(size: 14, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                readiness("Tunnel setup", ready: cloudflareSettings.hasLocalConfiguration)
                readiness("DNS API", ready: cloudflareSettings.hasAPIConfiguration)
            }
            CloudflareEntry(title: "Tunnel name", text: draft.tunnelName)
            CloudflareEntry(title: "API token", text: draft.apiToken, secret: true)
            DisclosureGroup(isExpanded: $showAdvancedSettings) {
                VStack(spacing: 14) {
                    CloudflareEntry(title: "Tunnel ID", text: draft.tunnelId)
                    CloudflareEntry(title: "Tunnel domain", text: draft.tunnelDomain)
                    CloudflareEntry(title: "Zone ID", text: draft.zoneId)
                    CloudflareEntry(title: "Account ID", text: draft.accountId)
                    CloudflareEntry(title: "Credentials file", text: draft.credentialsFilePath)
                    CloudflareEntry(title: "Cloudflared config", text: draft.configPath)
                }
                .padding(.top, 14)
            } label: {
                Text("Advanced settings").fontWeight(.medium)
            }
        }
    }

    private func readiness(_ title: String, ready: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: ready ? "checkmark.circle" : "exclamationmark.circle")
                .foregroundStyle(ready ? Color.workspaceGreen : .orange)
            Text(title).foregroundStyle(Color.workspaceSecondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(ready ? "Configured" : "Incomplete")
        .help(ready ? "Configured" : "Incomplete")
    }

    @ViewBuilder
    private var validation: some View {
        let issues = TunnelConfigRenderer(settings: cloudflareSettings)
            .validationIssues(routes: store.tunnelRoutes, sites: store.sites, projects: store.appProjects)
            + CloudflareService.identifierIssues(NestValidation.normalizedCloudflareSettings(cloudflareSettings))
        if !issues.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Label("Configuration issues", systemImage: "exclamationmark.triangle")
                    .fontWeight(.semibold).foregroundStyle(.primary, .orange)
                    .accessibilityAddTraits(.isHeader)
                Text(issues.joined(separator: "\n"))
                    .lineSpacing(5)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(Color.workspaceSecondary)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.orange.opacity(0.07), in: .rect(cornerRadius: 10))
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Menu {
                Button("Import Settings…") { importSettings = true }
                Button(hasUnsavedChanges ? "Export Saved Settings…" : "Export Settings…") {
                    exportSettings = true
                }
            } label: {
                Label("Transfer", systemImage: "arrow.left.arrow.right")
                    .foregroundStyle(Color.workspaceSecondary)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Transfer Settings")
            .accessibilityLabel("Transfer Settings")
            Spacer(minLength: 0)
            if hasUnsavedChanges {
                Text("Unsaved changes").foregroundStyle(Color.workspaceSecondary)
            }
            Button("Auto Detect") {
                documents.cloudflareDraft = cloudflareSettings.mergingDetected(CloudflareSettings.detectDefaults())
            }
            .buttonStyle(WorkspaceButtonStyle())

            Button("Save") { persistSettings() }
                .buttonStyle(WorkspaceButtonStyle(primary: true))
                .keyboardShortcut("s", modifiers: .command)
        }
        .padding(.horizontal, layout.inset)
        .frame(minHeight: layout.footerHeight)
        .overlay(alignment: .top) { Color.workspaceLine.frame(height: 1) }
    }

    // MARK: - Actions

    @discardableResult
    private func persistSettings() -> Bool {
        let normalized = NestValidation.normalizedCloudflareSettings(cloudflareSettings)
        let saved = store.replaceCloudflareSettings(normalized)
        if saved {
            documents.cloudflareDraft = nil
        } else {
            documents.cloudflareDraft = normalized
            statusMessage = store.saveError(.settings)
        }
        return saved
    }

    private func syncTunnelConfig() {
        processController.syncTunnels(store: store)
    }

    private func handleSettingsExport(_ result: Result<URL, Error>) {
        guard case .failure(let error) = result else { return }
        if let cocoaError = error as? CocoaError, cocoaError.code == .userCancelled { return }
        statusMessage = "Could not export Cloudflare settings: \(error.localizedDescription)"
    }

    private func handleSettingsImport(_ result: Result<URL, Error>) {
        guard case .success(let url) = result else { return }
        // Nest is not sandboxed, so the URL is usually readable without a security scope.
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        do {
            let data = try Data(contentsOf: url)
            let typedToken = documents.cloudflareDraft?.apiToken
            try store.importCloudflareSettings(from: data)
            var imported = store.settings.cloudflareSettings
            // Exports never hold the token, so one typed but not saved yet has to survive.
            if let typedToken, typedToken != imported.apiToken {
                imported.apiToken = typedToken
                documents.cloudflareDraft = imported
                statusMessage = "Cloudflare settings imported. Save to keep the API token you typed."
            } else {
                documents.cloudflareDraft = nil
                statusMessage = "Cloudflare settings imported."
            }
        } catch {
            statusMessage = error.localizedDescription
        }
    }
}

private struct CloudflareEntry: View {
    let title: String
    @Binding var text: String
    var secret = false
    @FocusState private var focused: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text(title)
                .fontWeight(.medium)
                .frame(width: 124, alignment: .leading)
            VStack(alignment: .leading, spacing: 7) {
                Group {
                    if secret {
                        SecureField("API token", text: $text)
                    } else {
                        TextField("", text: $text)
                    }
                }
                .textFieldStyle(.plain)
                .accessibilityLabel(title)
                .focused($focused)
                .autocorrectionDisabled()
                .padding(.horizontal, 11)
                .frame(maxWidth: .infinity, minHeight: 35)
                .background(Color.workspaceControl.opacity(0.65), in: .rect(cornerRadius: 9))
                .overlay {
                    RoundedRectangle(cornerRadius: 9)
                        .strokeBorder(focused ? Color.workspaceAccent : .workspaceLine, lineWidth: focused ? 2 : 1)
                }
                if secret {
                    Text("Stored in Keychain and excluded from exports.")
                        .foregroundStyle(Color.workspaceSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

// MARK: - Export Document

private struct CloudflareSettingsDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }

    let settings: CloudflareSettings

    init(settings: CloudflareSettings) {
        self.settings = settings
    }

    init(configuration: ReadConfiguration) throws {
        let data = configuration.file.regularFileContents ?? Data()
        settings = try JSONDecoder().decode(CloudflareSettings.self, from: data)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(settings)
        return FileWrapper(regularFileWithContents: data)
    }
}
