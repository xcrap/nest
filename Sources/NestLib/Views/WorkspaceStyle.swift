import SwiftUI

/// The compact layout preserves the same actions at the window's minimum size.
struct WorkspaceLayout: Equatable {
    var compact = false
    var short = false
    var inset: CGFloat { compact ? 20 : 34 }
    var rowHeight: CGFloat { short ? 62 : 72 }
    var headingInset: CGFloat { short ? 8 : 13 }
    var footerHeight: CGFloat { short ? 52 : 64 }
    var actionsWidth: CGFloat { compact ? 87 : 104 }
    var controlWidth: CGFloat { 56 }
}

extension EnvironmentValues {
    @Entry var workspaceLayout = WorkspaceLayout()
}

extension Color {
    static let workspaceSurface = adaptive(0xffffff, 0x1b1c20)
    static let workspaceSidebar = adaptive(0xf1f4f8, 0x24262c)
    static let workspaceControl = adaptive(0xf1f3f6, 0x26282e)
    static let workspaceSegment = adaptive(0xffffff, 0x393c44)
    static let workspaceSecondary = adaptive(0x606a79, 0xa6acb7)
    static let workspaceAccent = adaptive(0x1767cc, 0x97c6ff)
    static let workspaceSelection = adaptive(0xdceaff, 0x30405a)
    static let workspaceBlue = adaptive(0x176fe0, 0x2679e6)
    static let workspaceGreen = adaptive(0x11855d, 0x50d49a)
    static let workspaceOrange = adaptive(0xa85200, 0xffb35c)
    static let workspaceRed = adaptive(0xc42b1c, 0xff8a7d)
    static let workspaceDanger = adaptive(0xc42b1c, 0xc93a2b)
    static let workspaceLine = Color.primary.opacity(0.10)

    private static func adaptive(_ light: Int, _ dark: Int) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let rgb = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: 1)
        })
    }
}

/// Secondary text and icons in rows. A selected row is filled with the accent colour, where the
/// usual grey can hardly be seen.
struct WorkspaceRowSecondary: ShapeStyle {
    func resolve(in environment: EnvironmentValues) -> Color {
        environment.backgroundProminence == .increased ? .white.opacity(0.88) : .workspaceSecondary
    }
}

extension ShapeStyle where Self == WorkspaceRowSecondary {
    static var workspaceRowSecondary: WorkspaceRowSecondary { WorkspaceRowSecondary() }
}

struct WorkspaceButtonStyle: ButtonStyle {
    var primary = false
    /// A main action that can't be taken back.
    var destructive = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: primary ? .semibold : .medium))
            .lineLimit(1)
            .padding(.horizontal, 12)
            .frame(height: primary ? 35 : 31)
            .foregroundStyle(primary || destructive ? Color.white : .primary)
            .background(destructive ? Color.workspaceDanger : primary ? Color.workspaceBlue : Color.workspaceControl.opacity(0.62), in: .rect(cornerRadius: 9))
            .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(Color.workspaceLine) }
            .contentShape(.rect(cornerRadius: 9))
            .opacity(!enabled ? 0.48 : configuration.isPressed ? 0.7 : 1)
    }
}

/// macOS greys out its own switches in windows that are not in front, which makes an enabled
/// site look disabled. This one keeps its colour, and only dims when it really is disabled.
public struct WorkspaceSwitchStyle: ToggleStyle {
    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        LabeledContent {
            Button {
                configuration.isOn.toggle()
            } label: {
                WorkspaceSwitch(isOn: configuration.isOn)
            }
            .buttonStyle(.plain)
        } label: {
            configuration.label
        }
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) { configuration.label }.toggleStyle(.switch)
        }
    }
}

public extension ToggleStyle where Self == WorkspaceSwitchStyle {
    static var workspaceSwitch: WorkspaceSwitchStyle { WorkspaceSwitchStyle() }
}

private struct WorkspaceSwitch: View {
    let isOn: Bool
    @Environment(\.isEnabled) private var enabled
    @Environment(\.controlSize) private var controlSize
    @Environment(\.backgroundProminence) private var prominence
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let small = controlSize == .small || controlSize == .mini
        // A selected row is as blue as the switch, so there the colours are swapped.
        let selected = prominence == .increased
        Capsule()
            .fill(isOn ? (selected ? Color.white : .workspaceBlue) : (selected ? Color.black.opacity(0.18) : .primary.opacity(0.16)))
            .overlay { Capsule().strokeBorder(selected ? Color.white.opacity(0.85) : .workspaceLine) }
            .overlay(alignment: isOn ? .trailing : .leading) {
                Circle().fill(isOn && selected ? Color.workspaceBlue : .white)
                    .shadow(color: .black.opacity(0.25), radius: 1, y: 0.5)
                    .padding(2)
            }
            .frame(width: small ? 32 : 38, height: small ? 18 : 22)
            .contentShape(.capsule)
            .contentShape(.focusEffect, .capsule)
            .opacity(enabled ? 1 : 0.48)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: isOn)
    }
}

struct WorkspaceIconButton: View {
    let title: String
    let icon: String
    let action: () -> Void
    @State private var hovered = false
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 15))
                .foregroundStyle(hovered ? AnyShapeStyle(.primary) : AnyShapeStyle(.workspaceRowSecondary))
                .frame(width: 28, height: 28)
                .background(Color.primary.opacity(hovered && enabled ? 0.07 : 0), in: .rect(cornerRadius: 7))
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .accessibilityLabel(title)
        .help(title)
    }
}

struct WorkspaceMenu<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        Menu(content: content) {
            Image(systemName: "ellipsis").font(.system(size: 16, weight: .medium))
                .foregroundStyle(.workspaceRowSecondary)
                .frame(width: 27, height: 28)
                .contentShape(.rect)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(title)
        .accessibilityLabel(title)
    }
}

struct WorkspaceHeading<Actions: View>: View {
    @Environment(\.workspaceLayout) private var layout
    let title: String
    var summary = ""
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        HStack(spacing: 12) {
            Text(title).font(.system(size: layout.compact ? 25 : 28, weight: .bold))
                .accessibilityAddTraits(.isHeader).fixedSize()
            if !summary.isEmpty {
                ViewThatFits(in: .horizontal) {
                    Text(summary).font(.system(size: 13)).foregroundStyle(Color.workspaceSecondary)
                        .padding(.top, 6).fixedSize()
                    Color.clear.frame(width: 0, height: 0).accessibilityLabel(summary)
                }
            }
            Spacer(minLength: 0)
            actions().layoutPriority(1)
        }
        .frame(minHeight: 40)
        .padding(.horizontal, layout.inset)
        .padding(.top, layout.headingInset)
        .padding(.bottom, layout.short ? 14 : 22)
    }
}

struct WorkspaceSearch: View {
    @Environment(\.workspaceLayout) private var layout
    @FocusState private var focused: Bool
    let placeholder: String
    @Binding var text: String

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass").accessibilityHidden(true)
            TextField(placeholder, text: $text)
                .textFieldStyle(.plain)
                .foregroundStyle(.primary)
                .focused($focused)
                .onExitCommand {
                    if text.isEmpty { focused = false } else { text = "" }
                }
            if !text.isEmpty {
                Button("Clear search", systemImage: "xmark.circle.fill") { text = ""; focused = true }
                    .labelStyle(.iconOnly).buttonStyle(.plain)
            } else if !focused && !layout.compact {
                Text("⌘ F").font(.system(size: 11)).padding(.horizontal, 4).padding(.vertical, 1)
                    .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(Color.workspaceLine) }
                    .accessibilityHidden(true)
            }
        }
        .font(.system(size: 13))
        .foregroundStyle(Color.workspaceSecondary)
        .padding(.horizontal, 10)
        .frame(width: layout.compact ? 174 : 214, height: 35)
        .background(Color.workspaceControl.opacity(0.7), in: .rect(cornerRadius: 9))
        .overlay {
            RoundedRectangle(cornerRadius: 9).strokeBorder(focused ? Color.accentColor : .workspaceLine, lineWidth: focused ? 2 : 1)
        }
        .background {
            Button("Find") { focused = true }
                .keyboardShortcut("f", modifiers: .command)
                .frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
        }
    }
}

struct WorkspaceTabs: View {
    let options: [String]
    @Binding var selection: String

    init(options: [String], selection: Binding<String>) {
        self.options = options
        self._selection = selection
    }

    init<Option: RawRepresentable & CaseIterable>(selection: Binding<Option>) where Option.RawValue == String {
        self.init(options: Option.allCases.map(\.rawValue), selection: Binding(
            get: { selection.wrappedValue.rawValue },
            set: { if let option = Option(rawValue: $0) { selection.wrappedValue = option } }
        ))
    }

    var body: some View {
        HStack(spacing: 1) {
            ForEach(options, id: \.self) { option in
                let selected = option == selection
                Button {
                    selection = option
                } label: {
                    HStack(spacing: 6) {
                        if option == "Pinned" { Image(systemName: "pin") }
                        if option == "Recent" { Image(systemName: "clock") }
                        Text(option)
                    }
                    .font(.system(size: 13, weight: selected ? .semibold : .medium))
                    .foregroundStyle(selected ? Color.primary : .workspaceSecondary)
                    .padding(.horizontal, 12).frame(minWidth: 57, minHeight: 27)
                    .background {
                        if selected {
                            RoundedRectangle(cornerRadius: 7).fill(Color.workspaceSegment)
                                .shadow(color: .black.opacity(0.12), radius: 2, y: 1)
                        }
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .fixedSize()
        .padding(3)
        .background(Color.workspaceControl, in: .rect(cornerRadius: 10))
    }
}

struct WorkspaceSort {
    enum Field: String, CaseIterable {
        case name = "Name", domain = "Domain", folder = "Folder"
    }

    var field: Field = .name
    var ascending = true

    mutating func choose(_ next: Field) {
        ascending = next == field ? !ascending : true
        field = next
    }

    func precedes(_ lhs: String, _ rhs: String) -> Bool {
        lhs.localizedStandardCompare(rhs) == (ascending ? .orderedAscending : .orderedDescending)
    }
}

struct WorkspaceSortMenu: View {
    @Binding var sort: WorkspaceSort

    var body: some View {
        Menu {
            Picker("Sort by", selection: $sort.field) {
                ForEach(WorkspaceSort.Field.allCases, id: \.self) { field in
                    Text(field.rawValue).tag(field)
                }
            }.pickerStyle(.inline)
            Divider()
            Picker("Order", selection: $sort.ascending) {
                Text("Ascending").tag(true)
                Text("Descending").tag(false)
            }.pickerStyle(.inline)
        } label: {
            HStack(spacing: 7) {
                Image(systemName: "arrow.up.arrow.down")
                Text("Sort by \(sort.field.rawValue.lowercased())")
                Image(systemName: "chevron.down").font(.system(size: 10, weight: .medium))
            }.font(.system(size: 13)).foregroundStyle(Color.workspaceSecondary)
        }
        .menuIndicator(.hidden)
        .menuStyle(.borderlessButton)
        .fixedSize()
    }
}

struct WorkspaceColumns: View {
    @Environment(\.workspaceLayout) private var layout
    let primary: String
    let secondary: String
    var last = "Enabled"
    var extra: CGFloat = 0
    var folder = false
    var sort: Binding<WorkspaceSort>?

    @ViewBuilder private func heading(_ title: String, _ key: WorkspaceSort.Field) -> some View {
        if let sort {
            Button {
                sort.wrappedValue.choose(key)
            } label: {
                HStack(spacing: 5) {
                    Text(title)
                    if sort.wrappedValue.field == key {
                        Image(systemName: sort.wrappedValue.ascending ? "arrow.up" : "arrow.down").font(.caption)
                    }
                }
            }
            .buttonStyle(.plain)
            .help("Sort by \(key.rawValue.lowercased())")
        } else {
            Text(title)
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            heading(primary, .name).frame(maxWidth: .infinity, alignment: .leading)
            heading(secondary, .domain).frame(maxWidth: .infinity, alignment: .leading)
            if folder && !layout.compact {
                heading("Folder", .folder).frame(maxWidth: .infinity, alignment: .leading)
            }
            Color.clear.frame(width: layout.actionsWidth + extra, height: 1)
            Text(last).frame(width: layout.controlWidth, alignment: .trailing)
        }
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(Color.workspaceSecondary)
        .padding(.top, layout.short ? 14 : 24)
        .padding(.bottom, 10)
        .padding(.horizontal, layout.inset)
    }
}

struct WorkspaceRow<Content: View>: View {
    @Environment(\.workspaceLayout) private var layout
    @State private var hovered = false
    var singleLine = false
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            Rectangle().fill(Color.workspaceLine).frame(height: 1)
            content().frame(minHeight: layout.rowHeight - (singleLine ? 9 : 1))
        }
        .padding(.horizontal, layout.inset)
        .background {
            RoundedRectangle(cornerRadius: 10)
                .fill(Color.primary.opacity(hovered ? 0.035 : 0))
                .padding(.horizontal, layout.inset - 10).padding(.vertical, 2)
        }
        .contentShape(.rect)
        .onHover { hovered = $0 }
    }
}

struct WorkspaceStatusDot: View {
    let running: Bool

    var body: some View {
        Circle().fill(running ? Color.workspaceGreen : .workspaceSecondary.opacity(0.65))
            .frame(width: 7, height: 7)
            .background { if running { Circle().fill(Color.workspaceGreen.opacity(0.10)).padding(-3) } }
            .accessibilityHidden(true)
    }
}

struct WorkspaceStatus<Actions: View>: View {
    let state: ApplyState
    var note: String?
    @ViewBuilder let actions: () -> Actions
    @Environment(\.workspaceLayout) private var layout
    @State private var showDetails = false

    private var indicator: (String, Color) {
        switch state {
        case .unverified: return ("circle.dashed", .workspaceSecondary)
        case .applying: return ("arrow.triangle.2.circlepath", .workspaceAccent)
        case .applied: return ("checkmark.circle", .workspaceGreen)
        case .pending: return ("clock", .orange)
        case .failed: return ("exclamationmark.triangle", .red)
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: indicator.0).font(.system(size: 15)).foregroundStyle(indicator.1)
            VStack(alignment: .leading, spacing: 3) {
                Text(state.label).font(.system(size: 13)).lineLimit(2).textSelection(.enabled)
                if let note { Text(note).font(.caption).lineLimit(2) }
            }
            .foregroundStyle(Color.workspaceSecondary)
            .help(state.label)
            if case .failed(let reason) = state {
                Button("Details") { showDetails = true }
                    .buttonStyle(.link)
                    .popover(isPresented: $showDetails) {
                        ScrollView { Text(reason).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                            .frame(width: 400).frame(maxHeight: 240).padding()
                    }
            }
            Spacer(minLength: 0)
            actions().buttonStyle(WorkspaceButtonStyle()).fixedSize()
        }
        .padding(.vertical, 9)
        .padding(.horizontal, layout.inset)
        .frame(minHeight: layout.footerHeight)
        .overlay(alignment: .top) { Color.workspaceLine.frame(height: 1) }
    }
}

struct CaddyStatus: View {
    @EnvironmentObject private var controller: ProcessController
    @EnvironmentObject private var store: SiteStore

    var body: some View {
        let state = controller.caddyApplyState
        let failed = if case .failed = state { true } else { false }
        WorkspaceStatus(state: state) {
            Button(failed ? "Retry" : "Apply", systemImage: "arrow.clockwise") {
                controller.applyCaddy(store: store, force: true)
            }
            .disabled(state.isBusy || store.caddyConfigurationError != nil || AppSettings.reviewDirectory != nil)
            .help("Validate all routes and reload Caddy if running")
        }
    }
}

struct WorkspaceFilePath: View {
    let path: String

    var body: some View {
        Text(path)
            .font(.system(size: 12, design: .monospaced))
            .foregroundStyle(Color.workspaceSecondary)
            .lineLimit(1).truncationMode(.middle)
            .textSelection(.enabled).help(path)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension View {
    func workspaceEditor() -> some View {
        frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Color.workspaceControl.opacity(0.35))
            .clipShape(.rect(cornerRadius: 12))
            .overlay {
                RoundedRectangle(cornerRadius: 12).strokeBorder(Color.workspaceLine)
                    .allowsHitTesting(false)
            }
    }
}
