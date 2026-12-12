import SwiftUI

/// The fields can scroll independently of the title, validation message and actions.
struct WorkspaceForm<Fields: View>: View {
    let title: String
    let icon: String
    let detail: String
    let actionTitle: String
    let canSave: Bool
    let error: String?
    var pending: String?
    var suggestion: String?
    var useSuggestion: (() -> Void)?
    let cancel: () -> Void
    let save: () -> Void
    @ViewBuilder let fields: Fields
    @State private var contentHeight: CGFloat = 340

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 9) {
                    Image(systemName: icon)
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(Color.workspaceAccent)
                        .accessibilityHidden(true)
                    Text(title).font(.system(size: 20, weight: .bold)).accessibilityAddTraits(.isHeader)
                }
                Text(detail).font(.body).foregroundStyle(Color.workspaceSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 28)
            .padding(.top, 25)
            .padding(.bottom, 6)

            ScrollView {
                VStack(alignment: .leading, spacing: 18) { fields }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 28)
                    .padding(.top, 16)
                    .padding(.bottom, 25)
                    .disabled(pending != nil)
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        min(416, ceil(proxy.size.height))
                    } action: { height in
                        contentHeight = height
                    }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(minHeight: 160, idealHeight: contentHeight, maxHeight: contentHeight)

            if let error {
                HStack(spacing: 12) {
                    ViewThatFits(in: .vertical) {
                        WorkspaceFormNotice(message: error, isError: true).fixedSize(horizontal: false, vertical: true)
                        ScrollView { WorkspaceFormNotice(message: error, isError: true) }
                    }
                    .frame(maxHeight: 64)
                    if let suggestion, let useSuggestion {
                        Button(suggestion, action: useSuggestion).buttonStyle(WorkspaceButtonStyle())
                    }
                }
                .padding(.horizontal, 28)
                .padding(.bottom, 16)
            }

            Color.workspaceLine.frame(height: 1)
            HStack(spacing: 10) {
                if let pending {
                    ProgressView().controlSize(.small)
                    Text(pending).foregroundStyle(Color.workspaceSecondary)
                }
                Spacer()
                Button("Cancel", action: cancel)
                    .buttonStyle(WorkspaceButtonStyle())
                    .keyboardShortcut(.cancelAction)
                Button(actionTitle, action: save)
                    .buttonStyle(WorkspaceButtonStyle(primary: true))
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave || pending != nil)
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 17)
        }
        .frame(width: 550)
        .background(Color.workspaceSurface)
    }
}

struct WorkspaceFormField<Content: View>: View {
    let title: String
    var optional = false
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 7) {
                Text(title).font(.body.weight(.medium))
                if optional {
                    Text("Optional").font(.callout).foregroundStyle(Color.workspaceSecondary)
                }
            }
            .accessibilityHidden(true)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct WorkspaceFormInput<Field: Hashable>: View {
    let title: String
    @Binding var text: String
    let prompt: String
    let focus: FocusState<Field?>.Binding
    let field: Field
    var suffix: String?
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        HStack(spacing: 8) {
            TextField(title, text: $text, prompt: Text(prompt))
                .textFieldStyle(.plain)
                .labelsHidden()
                .font(.system(size: 14))
                .focused(focus, equals: field)
            if let suffix {
                Text(suffix).foregroundStyle(Color.workspaceSecondary).accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 11)
        .frame(minHeight: 36)
        .background(Color.workspaceControl.opacity(0.65), in: .rect(cornerRadius: 9))
        .overlay {
            let focused = enabled && focus.wrappedValue == field
            RoundedRectangle(cornerRadius: 9)
                .strokeBorder(focused ? Color.workspaceAccent : .workspaceLine, lineWidth: focused ? 2 : 1)
                .allowsHitTesting(false)
        }
    }
}

struct WorkspaceFormNotice: View {
    let message: String
    var isError = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(isError ? Color.red : Color.orange)
                .accessibilityHidden(true)
            Text(message).font(.body).textSelection(.enabled)
                .foregroundStyle(isError ? Color.red : Color.workspaceSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
