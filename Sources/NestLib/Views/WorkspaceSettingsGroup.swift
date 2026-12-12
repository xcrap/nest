import SwiftUI

/// A section on the settings surface, with one optional action and room for full width rows.
struct WorkspaceSettingsGroup<Actions: View, Content: View>: View {
    private let title: String
    private let actions: Actions
    private let content: Content

    init(_ title: String, @ViewBuilder actions: () -> Actions = { EmptyView() },
         @ViewBuilder content: () -> Content) {
        self.title = title
        self.actions = actions()
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                actions
            }
            .frame(minHeight: 26)
            .padding(.bottom, 8)
            Color.workspaceLine.frame(height: 1)
            content
        }
        .font(.system(size: 13))
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct WorkspacePathIssues: View {
    let required: [String]
    let optional: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(required, id: \.self) { issue in
                Label {
                    Text(issue).textSelection(.enabled)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
            }
            if !optional.isEmpty {
                DisclosureGroup("Optional tools without paths (\(optional.count))") {
                    VStack(alignment: .leading, spacing: 7) {
                        ForEach(optional, id: \.self) { issue in
                            Text(issue).textSelection(.enabled)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 6)
                }
                .foregroundStyle(Color.workspaceSecondary)
            }
        }
        .font(.system(size: 13))
        .fixedSize(horizontal: false, vertical: true)
    }
}
