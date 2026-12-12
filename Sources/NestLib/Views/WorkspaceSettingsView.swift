import SwiftUI

private enum SettingsTab: String, CaseIterable, Identifiable {
    case environment = "Environment"
    case runtimePaths = "Paths"
    case configuration = "Config"
    case cloudflare = "Cloudflare"

    var id: String { rawValue }
}

public struct WorkspaceSettingsView: View {
    @State private var selection: SettingsTab = .environment

    @Environment(\.workspaceLayout) private var layout
    @AppStorage("workspaceAppearance") private var appearance = "system"

    public init() {}

    public var body: some View {
        VStack(spacing: 0) {
            WorkspaceHeading(title: "Settings") {
                Menu {
                    Picker("Appearance", selection: $appearance) {
                        Text("Follow System").tag("system")
                        Text("Light").tag("light")
                        Text("Dark").tag("dark")
                    }.pickerStyle(.inline)
                } label: {
                    Label("Appearance", systemImage: "circle.lefthalf.filled")
                        .foregroundStyle(Color.workspaceSecondary)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
            WorkspaceTabs(selection: $selection)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, layout.inset)
                .padding(.bottom, layout.short ? 6 : 12)

            Group {
                switch selection {
                case .environment:
                    EnvironmentChecksView()
                case .runtimePaths:
                    RuntimePathsView()
                case .configuration:
                    ConfigPreviewView()
                case .cloudflare:
                    CloudflareView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
