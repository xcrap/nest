import SwiftUI
import AppKit

private struct SidebarSelectionKey: FocusedValueKey {
    typealias Value = Binding<SidebarItem>
}

private struct SidebarVisibilityKey: FocusedValueKey {
    typealias Value = Binding<Bool>
}

public extension FocusedValues {
    var nestSidebarVisible: Binding<Bool>? {
        get { self[SidebarVisibilityKey.self] }
        set { self[SidebarVisibilityKey.self] = newValue }
    }

    /// The focused window's sidebar section, for the View menu commands.
    var sidebarSelection: Binding<SidebarItem>? {
        get { self[SidebarSelectionKey.self] }
        set { self[SidebarSelectionKey.self] = newValue }
    }
}

/// View menu: Toggle Sidebar (⌘B) and one ⌘1…⌘6 item per sidebar section.
public struct SectionCommands: Commands {
    @FocusedBinding(\.sidebarSelection) private var selection

    @FocusedBinding(\.nestSidebarVisible) private var visible

    public init() {}

    public var body: some Commands {
        CommandGroup(replacing: .sidebar) {
            Button("Toggle Sidebar") {
                visible?.toggle()
            }
            .keyboardShortcut("b", modifiers: .command)
            .disabled(visible == nil)

            Divider()

            ForEach(Array(SidebarItem.allCases.enumerated()), id: \.element) { index, item in
                Button(item.rawValue) { selection = item }
                    .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: .command)
                    .disabled(selection == nil)
            }
        }
    }
}
