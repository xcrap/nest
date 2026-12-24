import SwiftUI

public struct TunnelSyncPreviewView: View {
    private let preview: TunnelSyncPreview
    private let onImport: ([TunnelRoute]) -> Void
    private let onPublish: () -> Void
    private let onCancel: () -> Void

    public init(preview: TunnelSyncPreview, onImport: @escaping ([TunnelRoute]) -> Void,
                onPublish: @escaping () -> Void, onCancel: @escaping () -> Void) {
        self.preview = preview
        self.onImport = onImport
        self.onPublish = onPublish
        self.onCancel = onCancel
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Review Cloudflare sync")
                        .fontWeight(.medium)
                        .foregroundStyle(Color.workspaceSecondary)
                    Text(preview.tunnelName)
                        .font(.system(size: 20, weight: .semibold))
                        .lineLimit(2).truncationMode(.middle).help(preview.tunnelName)
                        .accessibilityAddTraits(.isHeader)
                    Text(preview.tunnelID)
                        .font(.system(size: 13, design: .monospaced))
                        .foregroundStyle(Color.workspaceSecondary)
                }
                .textSelection(.enabled)
                Spacer(minLength: 0)
                WorkspaceIconButton(title: "Close", icon: "xmark", action: onCancel)
            }
            if preview.hasChanges {
                Text("Publishing replaces the tunnel rule list and creates missing DNS records. Existing DNS records and WARP settings stay in place.")
                    .foregroundStyle(Color.workspaceSecondary)
                    .lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 14)
            }
            Color.workspaceLine.frame(height: 1).padding(.top, 18)
            if preview.hasChanges {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        // Each sheet represents one immutable, ordered Cloudflare snapshot.
                        ForEach(Array(preview.changes.enumerated()), id: \.offset) { _, change in
                            let appearance = style(for: change.kind)
                            RouteDetailRow(icon: appearance.icon, tone: appearance.color,
                                           title: change.title, detail: change.detail,
                                           status: change.kind.rawValue, importable: change.importable)
                        }
                    }
                    .id(preview.confirmationID)
                }
                .scrollBounceBehavior(.basedOnSize)
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "checkmark.circle")
                        .font(.system(size: 30)).foregroundStyle(Color.workspaceGreen)
                        .accessibilityHidden(true)
                    Text("Rules already match").font(.system(size: 16, weight: .semibold))
                    Text("Publishing checks DNS and creates any missing records.")
                        .foregroundStyle(Color.workspaceSecondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(alignment: .bottom) { Color.workspaceLine.frame(height: 1) }
            }
            footer
        }
        .font(.system(size: 13))
        .padding(24)
        .frame(width: 584, height: 500)
        .background(Color.workspaceSurface)
    }

    private var footer: some View {
        let count = preview.importableRoutes.count
        return VStack(alignment: .leading, spacing: 16) {
            if count > 0 {
                Text("Import copies the marked routes into Nest for another review. Replacing the rules now removes those routes from Cloudflare.")
                    .lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(Color.workspaceSecondary)
            }
            HStack(spacing: 10) {
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(WorkspaceButtonStyle())
                Spacer()
                if count > 0 {
                    Button(count == 1 ? "Import 1 Route" : "Import \(count) Routes") {
                        onImport(preview.importableRoutes)
                    }
                    .buttonStyle(WorkspaceButtonStyle(primary: true))
                }
                if preview.requiresConfirmation {
                    Button("Replace Rules", role: .destructive, action: onPublish)
                        .buttonStyle(WorkspaceButtonStyle(primary: true, destructive: true))
                } else {
                    Button("Publish", action: onPublish)
                        .buttonStyle(WorkspaceButtonStyle(primary: true))
                }
            }
        }
        .padding(.top, 18)
    }

    private func style(for kind: TunnelSyncPreview.Change.Kind) -> (icon: String, color: Color) {
        switch kind {
        case .add: return ("plus", .workspaceGreen)
        case .update: return ("arrow.left.arrow.right", .workspaceAccent)
        case .reorder: return ("arrow.up.arrow.down", .workspaceAccent)
        case .remove: return ("trash", .red)
        }
    }
}
