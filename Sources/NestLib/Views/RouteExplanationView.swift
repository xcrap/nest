import SwiftUI

public struct RouteExplanationView: View {
    @EnvironmentObject private var store: SiteStore
    @Environment(\.dismiss) private var dismiss
    @State private var report: RouteExplanation?
    @State private var error: String?
    @State private var refreshing = true
    @State private var revision = 0
    private let hostname: String

    public init(hostname: String) {
        self.hostname = hostname
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Explain Route")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Color.workspaceSecondary)
                    Text(hostname)
                        .font(.system(size: 20, weight: .semibold))
                        .lineLimit(2).truncationMode(.middle).help(hostname)
                        .accessibilityAddTraits(.isHeader)
                        .textSelection(.enabled)
                }
                Spacer(minLength: 0)
                if refreshing { ProgressView().controlSize(.small).accessibilityLabel("Checking local routing") }
                WorkspaceIconButton(title: "Refresh", icon: "arrow.clockwise") { revision += 1 }
                    .disabled(refreshing)
                WorkspaceIconButton(title: "Close", icon: "xmark") { dismiss() }
            }
            .padding(.bottom, 20)

            Color.workspaceLine.frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if let report {
                        ForEach(report.rows, id: \.label) { row in
                            RouteDetailRow(icon: row.warning ? "exclamationmark.triangle" : icon(for: row.label),
                                           tone: row.warning ? .orange : .workspaceAccent,
                                           title: row.label, detail: row.detail,
                                           status: row.warning ? "Warning" : nil)
                        }
                    } else if let error {
                        RouteDetailRow(icon: "exclamationmark.circle", tone: .red,
                                       title: "Could not check this route", detail: error)
                    } else {
                        Text("Checking local routing…")
                            .foregroundStyle(Color.workspaceSecondary)
                            .padding(.vertical, 22)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)

            HStack {
                Button("Copy Report", systemImage: "doc.on.doc") {
                    guard let report else { return }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(report.text, forType: .string)
                }
                .buttonStyle(WorkspaceButtonStyle())
                .disabled(report == nil || refreshing)
                Spacer()
                Button("Done") { dismiss() }
                    .buttonStyle(WorkspaceButtonStyle(primary: true))
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 20)
        }
        .font(.system(size: 13))
        .padding(24)
        .frame(width: 580, height: 480)
        .background(Color.workspaceSurface)
        .task(id: revision) {
            refreshing = true
            do {
                let snapshot = try await RouteExplanation.inspect(hostname: hostname, store: store)
                guard !Task.isCancelled else { return }
                report = snapshot
                error = nil
            } catch {
                guard !Task.isCancelled else { return }
                report = nil
                self.error = error.localizedDescription
            }
            refreshing = false
        }
    }

    private func icon(for label: String) -> String {
        switch label {
        case "Site", "Local domain": return "globe"
        case "Project": return "square.3.layers.3d"
        case "Document root": return "folder"
        case "Override references": return "doc.text"
        case "Saved origin", "Active Caddy", "Tunnel origin": return "arrow.right"
        case "Saved public routes": return "network"
        default: return label.hasPrefix("TCP ") ? "terminal" : "info.circle"
        }
    }
}

/// Shared typography and alignment for local routing details and remote sync changes.
struct RouteDetailRow: View {
    let icon: String
    let tone: Color
    let title: String
    let detail: String
    var status: String?
    var importable = false

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(tone)
                .frame(width: 32, height: 32)
                .background(tone.opacity(0.10), in: .rect(cornerRadius: 9))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(title).font(.system(size: 14, weight: .semibold))
                    if let status {
                        Spacer(minLength: 0)
                        Text(status).font(.system(size: 13, weight: .medium))
                            .foregroundStyle(tone).fixedSize()
                    }
                }
                Text(detail).foregroundStyle(Color.workspaceSecondary).lineSpacing(2)
                if importable {
                    Label("Available to import", systemImage: "square.and.arrow.down")
                        .foregroundStyle(Color.workspaceAccent)
                }
            }
            .font(.system(size: 13))
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
        }
        .padding(.vertical, 12)
        .frame(minHeight: 62)
        .overlay(alignment: .bottom) { Color.workspaceLine.frame(height: 1) }
        .accessibilityElement(children: .combine)
    }
}
