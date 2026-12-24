import SwiftUI
import AppKit

/// The last completed run, kept across view instances so switching tabs or re-activating the
/// app shows it at once and only re-runs the checks once it is stale.
@MainActor
private enum EnvironmentCheckCache {
    static var checks: [PrerequisiteChecker.CheckResult] = []
    static var helperStatus: PFHelperStatus = .unsupported
    static var completedAt: Date?
}

public struct EnvironmentChecksView: View {
    /// Automatic re-runs (appearing, app activation) are skipped within this window; an
    /// explicit Recheck or a state change Nest caused always runs.
    static let automaticRecheckInterval: TimeInterval = 30

    @Environment(\.workspaceLayout) private var layout
    @EnvironmentObject private var store: SiteStore
    @EnvironmentObject private var processController: ProcessController
    @State private var checkTask: Task<Void, Never>?
    @State private var delayedRecheck: Task<Void, Never>?
    @State private var recheckRequested = false
    @State private var checks: [PrerequisiteChecker.CheckResult] = EnvironmentCheckCache.checks
    @State private var helperStatus: PFHelperStatus = EnvironmentCheckCache.helperStatus
    @State private var helperMessage: String?
    @State private var confirmUninstall = false

    private var isChecking: Bool { checkTask != nil }
    // Path validation is a few stat calls, so it always reflects the current settings.
    private var runtimeIssues: [String] { store.settings.runtimePaths.validate() }
    private var optionalRuntimeIssues: [String] { store.settings.runtimePaths.optionalIssues() }

    public init() {}

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                if !store.persistenceErrors.isEmpty {
                    WorkspaceSettingsGroup("Storage") {
                        VStack(alignment: .leading, spacing: 12) {
                            ForEach(storageFiles, id: \.self) { file in
                                StorageRecoveryRow(file: file)
                            }
                            if storageFiles.isEmpty {
                                storageMessages
                            } else {
                                DisclosureGroup("Storage details") { storageMessages.padding(.top, 8) }
                            }
                        }
                        .padding(.top, 14)
                    }
                }
                WorkspaceSettingsGroup("Services") {
                    EnvironmentServiceRow(
                        name: "FrankenPHP", icon: "bolt",
                        running: processController.frankenphpRunning,
                        error: processController.frankenphpError,
                        onStart: startFrankenPHP, onStop: processController.stopFrankenPHP
                    )
                    Color.workspaceLine.frame(height: 1)
                    EnvironmentServiceRow(
                        name: "Cloudflared", icon: "network",
                        running: processController.cloudflaredRunning,
                        error: processController.cloudflaredError,
                        onStart: startCloudflared, onStop: processController.stopCloudflared
                    )
                    Color.workspaceLine.frame(height: 1)
                    EnvironmentServiceRow(
                        name: "MariaDB", icon: "cylinder",
                        running: processController.mariadbRunning,
                        error: processController.mariadbError,
                        onStart: startMariaDB, onStop: processController.stopMariaDB
                    )
                }
                .disabled(AppSettings.reviewDirectory != nil)

                WorkspaceSettingsGroup("System checks", actions: {
                    if isChecking { ProgressView().controlSize(.small).accessibilityLabel("Checking system prerequisites") }
                    Button("Recheck", systemImage: "arrow.clockwise") { runChecks(force: true) }
                        .buttonStyle(WorkspaceButtonStyle())
                        .disabled(isChecking || AppSettings.reviewDirectory != nil)
                }) {
                    runtimeSummary
                    if AppSettings.reviewDirectory != nil {
                        Text("Live system checks are off in preview mode.")
                            .foregroundStyle(Color.workspaceSecondary)
                            .padding(.vertical, 12)
                    } else {
                        ForEach(checks) { check in
                            prerequisiteRow(check)
                        }
                    }
                }
            }
            .padding(.horizontal, layout.inset)
            .padding(.vertical, layout.short ? 16 : 22)
        }
        .background(Color.workspaceSurface)
        .onAppear { runChecks(force: false) }
        .onDisappear {
            checkTask?.cancel()
            checkTask = nil
            delayedRecheck?.cancel()
            delayedRecheck = nil
            recheckRequested = false
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            runChecks(force: false)
        }
        // Redirect and CA results depend on FrankenPHP; refresh them when it starts or stops.
        .onChange(of: processController.frankenphpRunning) { runChecks(force: true) }
        .alert("Uninstall the Nest Helper?", isPresented: $confirmUninstall) {
            Button("Uninstall", role: .destructive) { uninstallPFHelper() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Ports 80 and 443 will stop redirecting to FrankenPHP after the next restart, and .test sites will need the port in their URL.")
        }
    }

    // MARK: - Components

    private var storageMessages: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(store.persistenceErrors, id: \.self) { issue in
                Label {
                    Text(issue).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var runtimeSummary: some View {
        let required = runtimeIssues
        let optional = optionalRuntimeIssues
        return HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: required.isEmpty ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .font(.system(size: 15))
                .foregroundStyle(required.isEmpty ? Color.workspaceGreen : .orange)
                .frame(width: 20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text("Runtime binaries").font(.system(size: 14, weight: .medium))
                if required.isEmpty {
                    Text(optional.isEmpty ? "All runtime paths are valid." : "All configured binaries are valid.")
                        .foregroundStyle(Color.workspaceSecondary)
                }
                if !required.isEmpty || !optional.isEmpty {
                    WorkspacePathIssues(required: required, optional: optional)
                }
            }
        }
        .padding(.vertical, 14)
    }

    private func prerequisiteRow(_ check: PrerequisiteChecker.CheckResult) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Color.workspaceLine.frame(height: 1)
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Image(systemName: icon(for: check))
                    .foregroundStyle(color(for: check))
                    .font(.system(size: 15))
                    .frame(width: 20)
                    .accessibilityLabel(check.passed ? "Passed" : check.severity.rawValue.capitalized)
                VStack(alignment: .leading, spacing: 6) {
                    Text(check.name).font(.system(size: 14, weight: .medium))
                    Text(check.detail).foregroundStyle(Color.workspaceSecondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    if !check.fixCommands.isEmpty || (!check.passed && !check.fixHint.isEmpty) {
                        DisclosureGroup("Setup instructions") {
                            instructions(check)
                                .padding(.top, 8)
                        }
                        .padding(.top, 4)
                    }
                    if check.id == .pfAnchor {
                        helperActions(check)
                        if let helperMessage {
                            Text(helperMessage).textSelection(.enabled)
                                .foregroundStyle(Color.workspaceSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    } else if check.action != .none {
                        actionButton(for: check.action).buttonStyle(WorkspaceButtonStyle())
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, 14)
        }
    }

    private func instructions(_ check: PrerequisiteChecker.CheckResult) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if !check.passed && !check.fixHint.isEmpty && !check.fixCommands.contains(check.fixHint) {
                Text(check.fixHint)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(check.fixCommands, id: \.self) { command in
                HStack(alignment: .top, spacing: 8) {
                    Text(command)
                        .font(.system(size: 13, design: .monospaced))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 5)
                    WorkspaceIconButton(title: "Copy command", icon: "doc.on.doc") { copy(command) }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color.workspaceControl, in: .rect(cornerRadius: 9))
    }

    private func helperActions(_ check: PrerequisiteChecker.CheckResult) -> some View {
        HStack(spacing: 8) {
            actionButton(for: check.action)
            // Once installed, the helper can be repaired even if the last check passed.
            if [.enabled, .requiresApproval].contains(helperStatus) {
                if helperStatus == .enabled, check.action != .repairPFHelper {
                    Button("Repair") { repairPFHelper() }
                }
                if check.action != .uninstallPFHelper {
                    Button("Uninstall…") { confirmUninstall = true }
                }
            }
            if !check.passed, helperStatus != .enabled, processController.frankenphpRunning {
                Button("Retry Repair") { retryPortRedirectRepair() }
                    .help("Ask for an administrator password to reload the port redirect rules")
            }
        }
        .buttonStyle(WorkspaceButtonStyle())
    }

    private func icon(for check: PrerequisiteChecker.CheckResult) -> String {
        if check.passed { return "checkmark.circle.fill" }
        switch check.severity {
        case .info: return "info.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .error: return "xmark.circle.fill"
        }
    }

    private func color(for check: PrerequisiteChecker.CheckResult) -> Color {
        if check.passed { return .workspaceGreen }
        switch check.severity {
        case .info: return .workspaceAccent
        case .warning: return .orange
        case .error: return .red
        }
    }

    @ViewBuilder
    private func actionButton(for action: PrerequisiteChecker.CheckAction) -> some View {
        switch action {
        case .installPFHelper:
            Button("Install Helper") { installPFHelper() }
        case .repairPFHelper:
            Button("Repair") { repairPFHelper() }
        case .uninstallPFHelper:
            Button("Uninstall…") { confirmUninstall = true }
        case .openPFHelperSettings:
            Button("Open Settings") { PFHelperManager.openLoginItemsSettings() }
        case .none:
            EmptyView()
        }
    }

    // MARK: - Actions

    private var storageFiles: [StoreFile] {
        let files = StoreFile.allCases.filter { store.storageBackups[$0] != nil }
        let damaged = store.unreadableFiles.union(store.skippedRecords.keys)
        return files.filter { damaged.contains($0) } + files.filter { !damaged.contains($0) }
    }

    /// Checks launch several processes (dig, curl, pgrep, security), so automatic triggers reuse a
    /// recent result. A request while a run is in flight schedules one follow-up run instead of
    /// stacking another.
    private func runChecks(force: Bool) {
        guard AppSettings.reviewDirectory == nil else { return }
        if !force, let completedAt = EnvironmentCheckCache.completedAt, !checks.isEmpty,
           Date().timeIntervalSince(completedAt) < Self.automaticRecheckInterval {
            return
        }
        guard checkTask == nil else {
            if force { recheckRequested = true }
            return
        }
        checkTask = Task {
            let result = await BlockingWork.run(qos: .userInitiated) { () -> ([PrerequisiteChecker.CheckResult], PFHelperStatus) in
                let status = PFHelperManager.status
                return (PrerequisiteChecker.checkAll(pfHelperStatus: status), status)
            }
            // A cancelled run was already detached from checkTask by onDisappear.
            guard !Task.isCancelled else { return }
            checkTask = nil
            checks = result.0
            helperStatus = result.1
            EnvironmentCheckCache.checks = result.0
            EnvironmentCheckCache.helperStatus = result.1
            EnvironmentCheckCache.completedAt = Date()
            processController.recheckPortRedirect()
            if recheckRequested {
                recheckRequested = false
                runChecks(force: true)
            }
        }
    }

    private func installPFHelper() {
        do {
            try PFHelperManager.register()
            switch PFHelperManager.status {
            case .enabled:
                helperMessage = "Helper installed. Ports 80/443 will redirect automatically on every boot."
            case .requiresApproval:
                helperMessage = "Approve the helper in System Settings → General → Login Items & Extensions."
                PFHelperManager.openLoginItemsSettings()
            case .notFound:
                helperMessage = "Helper plist missing from app bundle. Reinstall Nest."
            case .notRegistered, .unknown, .unsupported:
                helperMessage = "Helper registration didn't take effect. Try again or reinstall Nest."
            }
        } catch {
            helperMessage = "Helper install failed: \(error.localizedDescription)"
        }
        runChecks(force: true)
    }

    private func repairPFHelper() {
        if PFHelperManager.repair() {
            helperMessage = "Helper repair requested. Checks will refresh in a few seconds."
        } else {
            helperMessage = "Helper repair could not be requested. Install or approve the helper first."
        }
        // launchd throttles the helper to one run every 5 seconds.
        scheduleRecheck()
    }

    private func retryPortRedirectRepair() {
        processController.retryPortRedirectRepair()
        helperMessage = "Retrying the port redirect repair. Checks will refresh in a few seconds."
        scheduleRecheck()
    }

    /// The wait is cancelled with the view, so a closed tab never re-runs checks behind the user's back.
    private func scheduleRecheck() {
        delayedRecheck?.cancel()
        delayedRecheck = Task {
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled else { return }
            delayedRecheck = nil
            runChecks(force: true)
        }
    }

    private func uninstallPFHelper() {
        do {
            try PFHelperManager.unregister()
            let helperPath = (Bundle.main.bundlePath as NSString)
                .appendingPathComponent("Contents/MacOS/NestPFHelper")
            helperMessage = "Helper unregistered. To remove existing PF files, run: sudo \"\(helperPath)\" --uninstall"
        } catch {
            helperMessage = "Helper uninstall failed: \(error.localizedDescription)"
        }
        runChecks(force: true)
    }

    private func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }

    private func startFrankenPHP() {
        processController.startFrankenPHP(store: store)
    }

    private func startMariaDB() {
        processController.startMariaDB(serverBinary: store.settings.runtimePaths.mariadbServer)
    }

    private func startCloudflared() {
        processController.startCloudflared(store: store)
    }

}

private struct EnvironmentServiceRow: View {
    @EnvironmentObject private var controller: ProcessController
    @Environment(\.workspaceLayout) private var layout
    let name: String
    let icon: String
    let running: Bool
    let error: String?
    let onStart: () -> Void
    let onStop: () -> Void

    var body: some View {
        let busy = controller.isServiceBusy(name)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(Color.workspaceSecondary)
                    .frame(width: 29, height: 29)
                    .background(Color.workspaceControl, in: .rect(cornerRadius: 8))
                    .accessibilityHidden(true)
                Text(name).font(.system(size: 14, weight: .medium))
                Spacer()
                HStack(spacing: 9) {
                    WorkspaceStatusDot(running: running)
                    Text(running ? "Running" : "Stopped")
                        .foregroundStyle(running ? Color.workspaceGreen : .workspaceSecondary)
                }
                .frame(width: 90, alignment: .leading)
                Button(action: running ? onStop : onStart) {
                    Text(busy ? "Wait…" : (running ? "Stop" : "Start")).frame(width: 46)
                }
                .buttonStyle(WorkspaceButtonStyle())
                .disabled(busy)
                .accessibilityLabel(busy ? "\(name) is busy" : "\(running ? "Stop" : "Start") \(name)")
            }
            if let error {
                Text(error)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(.red)
                    .padding(.leading, 41)
            }
        }
        .padding(.vertical, layout.short ? 11 : 14)
    }
}
