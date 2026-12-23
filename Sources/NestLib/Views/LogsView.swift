import SwiftUI

public struct LogsView: View {
    @EnvironmentObject var store: SiteStore
    @Environment(\.workspaceLayout) private var layout
    @State private var selectedLog: LogFile = .frankenphp
    @StateObject private var log = LogTailModel()
    @State private var autoRefresh = false
    @AppStorage("hideRoutineLogMessages") private var hideRoutine = true
    @State private var confirmClear = false
    @State private var clearError: String?

    enum LogFile: String, CaseIterable, Identifiable {
        case frankenphp = "FrankenPHP"
        case cloudflared = "Cloudflared"
        case mariadb = "MariaDB"

        var id: String { rawValue }
    }

    public init() {}

    public var body: some View {
        VStack(spacing: 0) {
            toolbar
            logContent
                .workspaceEditor()
                .padding(.horizontal, layout.inset)
                .padding(.bottom, layout.inset)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: LogSource(path: currentLogPath, hidesRoutine: hidesRoutine)) {
            log.follow(path: currentLogPath, hidingRoutine: hidesRoutine)
        }
        .task(id: autoRefresh) {
            guard autoRefresh else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { return }
                log.refresh()
            }
        }
        .alert("Clear \(selectedLog.rawValue) Log?", isPresented: $confirmClear) {
            Button("Clear", role: .destructive) { clearLog() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This permanently empties \(currentLogPath).")
        }
        .alert("Could Not Clear Log", isPresented: .init(get: { clearError != nil }, set: { if !$0 { clearError = nil } })) {
            Button("OK") { clearError = nil }
        } message: {
            Text(clearError ?? "")
        }
    }

    private var toolbar: some View {
        VStack(alignment: .leading, spacing: 0) {
            WorkspaceHeading(title: "Logs") {
                Toggle("Auto refresh", isOn: $autoRefresh)
                    .toggleStyle(.workspaceSwitch)
                    .controlSize(.small)
                    .help("Refresh every two seconds")
                WorkspaceIconButton(title: "Refresh log", icon: "arrow.clockwise") {
                    log.refresh()
                }
                .disabled(currentLogPath.isEmpty)
                WorkspaceIconButton(title: "Clear log", icon: "trash") {
                    confirmClear = true
                }
                .disabled(currentLogPath.isEmpty || AppSettings.reviewDirectory != nil)
            }
            WorkspaceTabs(selection: $selectedLog)
                .padding(.horizontal, layout.inset)
            if !currentLogPath.isEmpty {
                HStack(spacing: 12) {
                    WorkspaceFilePath(path: currentLogPath)
                    Spacer(minLength: 0)
                    if selectedLog == .frankenphp { routineControl }
                }
                .padding(.horizontal, layout.inset)
                .padding(.top, layout.short ? 12 : 20)
            }
        }
        .padding(.bottom, 14)
    }

    private var routineControl: some View {
        HStack(spacing: 8) {
            Text(!hideRoutine ? "Showing every message"
                 : log.hiddenLines == 1 ? "1 routine message hidden" : "\(log.hiddenLines.formatted()) routine messages hidden")
                .monospacedDigit()
                .foregroundStyle(Color.workspaceSecondary)
            Button(hideRoutine ? "Show" : "Hide Routine") { hideRoutine.toggle() }
                .buttonStyle(.link)
                .accessibilityLabel(hideRoutine ? "Show routine messages" : "Hide routine messages")
        }
        .font(.system(size: 12))
        .lineLimit(1)
        .fixedSize()
        .help("Routine messages are successful certificate renewals and Nest’s own status checks. Warnings and errors are never hidden.")
    }

    private var logContent: some View {
        Group {
            if currentLogPath.isEmpty {
                LogPlaceholder(icon: "doc.text.magnifyingglass", title: "No log file configured",
                               detail: "Set the log file path in Settings > Paths.")
            } else {
                // The text view stays mounted so it keeps its scroll position and selection
                // while the status changes; placeholders cover it instead.
                ZStack {
                    LogTextView(model: log)
                        .opacity(log.status == .content ? 1 : 0)
                        .accessibilityHidden(log.status != .content)
                    LogStatusPlaceholder(status: log.status, path: currentLogPath)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    // MARK: - Logic

    private struct LogSource: Equatable {
        let path: String
        let hidesRoutine: Bool
    }

    /// Only FrankenPHP writes routine messages that `LogLine` recognises.
    private var hidesRoutine: Bool { selectedLog == .frankenphp && hideRoutine }

    private var currentLogPath: String {
        switch selectedLog {
        case .frankenphp: return store.settings.runtimePaths.frankenphpLog
        case .cloudflared: return store.settings.runtimePaths.cloudflaredLog
        case .mariadb: return store.settings.runtimePaths.mariadbLog
        }
    }

    private func clearLog() {
        let path = currentLogPath
        guard !path.isEmpty else { return }
        do {
            try LogTailReader.truncate(path: path)
            log.reload()
        } catch {
            clearError = error.localizedDescription
        }
    }
}

/// What to show over the log text when there is no output to display.
struct LogStatusPlaceholder: View {
    let status: LogTailModel.Status
    let path: String
    var emptyTitle = "Log file is empty"
    var missingTitle = "Log file not found"
    var missingDetail: String?

    var body: some View {
        switch status {
        case .idle, .content:
            EmptyView()
        case .loading:
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.workspaceControl.opacity(0.35))
        case .missing:
            LogPlaceholder(
                icon: "questionmark.folder",
                title: missingTitle,
                detail: missingDetail ?? "Nothing exists at \(path) yet. The service creates it when it first writes; otherwise check the path in Settings > Paths."
            )
        case .unreadable(let message):
            LogPlaceholder(icon: "exclamationmark.triangle", title: "Can’t read the log file", detail: message, warning: true)
        case .empty:
            LogPlaceholder(icon: "doc.text", title: emptyTitle, detail: nil)
        case .quiet:
            LogPlaceholder(icon: "checkmark.circle", title: "No recent warnings or errors", detail: "Only routine messages were written, and they are hidden.")
        }
    }
}

/// Centered message shown instead of log output.
struct LogPlaceholder: View {
    let icon: String
    let title: String
    let detail: String?
    var warning = false

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(warning ? Color.orange : .workspaceSecondary)
                .accessibilityHidden(true)
            Text(title)
                .font(.system(size: 16, weight: .semibold))
            if let detail {
                Text(detail)
                    .font(.body)
                    .foregroundStyle(Color.workspaceSecondary)
                    .multilineTextAlignment(.center)
                    .textSelection(.enabled)
                    .frame(maxWidth: 420)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.workspaceControl.opacity(0.35))
        .accessibilityElement(children: .combine)
    }
}
