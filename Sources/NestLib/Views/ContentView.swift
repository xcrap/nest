import SwiftUI

public enum SidebarItem: String, CaseIterable, Identifiable {
    case sites = "Sites"
    case projects = "Projects"
    case tunnels = "Tunnels"
    case dns = "DNS"
    case logs = "Logs"
    case settings = "Settings"

    public var id: String { rawValue }

    public var icon: String {
        switch self {
        case .sites: return "globe"
        case .projects: return "square.stack.3d.up"
        case .tunnels: return "point.3.connected.trianglepath.dotted"
        case .dns: return "icloud"
        case .logs: return "doc.text.magnifyingglass"
        case .settings: return "gearshape"
        }
    }
}

public struct ContentView: View {
    @EnvironmentObject var store: SiteStore
    /// Not observed: only the sidebar service rows depend on service state, and they observe
    /// it themselves. Observing it here would re-render the whole window on every change.
    private let processController: ProcessController
    @SceneStorage("sidebarSelection") private var selection: SidebarItem = .sites

    public init(processController: ProcessController) {
        self.processController = processController
    }

    @SceneStorage("nestSidebarVisible") private var sidebarVisible = true
    @AppStorage("workspaceAppearance") private var appearance = "system"
    /// A form or an alert is attached to the main window.
    @State private var sheetOpen = false

    private func sheetChanged(_ notification: Notification, open: Bool) {
        guard let window = notification.object as? NSWindow, window.title == "Nest" else { return }
        sheetOpen = open || window.attachedSheet != nil
    }

    public var body: some View {
        HSplitView {
            if sidebarVisible {
                WorkspaceSidebar(selection: $selection, appearance: $appearance, visible: $sidebarVisible)
                    .frame(minWidth: 188, idealWidth: 216, maxWidth: 230)
            }
            GeometryReader { proxy in
                detail
                    .environment(\.workspaceLayout, WorkspaceLayout(compact: proxy.size.width < 735, short: proxy.size.height < 670))
                    .background(Color.workspaceSurface)
                    .overlay(alignment: .topLeading) {
                        if !sidebarVisible {
                            WorkspaceIconButton(title: "Show sidebar", icon: "sidebar.left") { sidebarVisible = true }
                                .padding(.leading, 84).offset(y: -26)
                        }
                    }
            }
            .frame(minWidth: 555)
        }
        .ignoresSafeArea(.container, edges: .top)
        .preferredColorScheme(appearance == "system" ? nil : (appearance == "light" ? .light : .dark))
        // Changing section removes the view a form belongs to, and what was typed in it.
        .focusedSceneValue(\.nestSidebarVisible, sheetOpen ? nil : $sidebarVisible)
        .focusedSceneValue(\.sidebarSelection, sheetOpen ? nil : $selection)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willBeginSheetNotification)) { sheetChanged($0, open: true) }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEndSheetNotification)) { sheetChanged($0, open: false) }
        .background(TunnelReviewPresenter())
        .onAppear { processController.markTunnelsPending(store: store) }
        .onChange(of: store.sites) {
            processController.applyCaddy(store: store)
            syncSavedTunnels()
        }
        .onChange(of: store.tunnelRoutes) { syncSavedTunnels() }
        .onChange(of: store.appProjects) {
            processController.applyCaddy(store: store)
            syncSavedTunnels()
        }
        .onChange(of: store.settings) {
            processController.markCaddyPending(store: store)
            syncSavedTunnels()
        }
        .onChange(of: store.caddyConfigurationError) { old, new in
            processController.storageIssueChanged(previous: old, current: new, caddy: true)
        }
        .onChange(of: store.tunnelConfigurationError) { old, new in
            processController.storageIssueChanged(previous: old, current: new, caddy: false)
        }
    }

    private var detail: some View {
        VStack(spacing: 0) {
            Group {
                switch selection {
                case .sites:
                    SitesView()
                case .projects:
                    ProjectsView()
                case .tunnels:
                    TunnelsView()
                case .dns:
                    DNSView()
                case .logs:
                    LogsView()
                case .settings:
                    WorkspaceSettingsView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if let error = store.lastSaveError ?? store.credentialError ?? store.caddyConfigurationError ?? store.tunnelConfigurationError {
                Divider()
                Text(error).font(.callout).foregroundStyle(.red).textSelection(.enabled).padding(10)
            }
        }
    }

    private func syncSavedTunnels() {
        processController.markTunnelsPending(store: store, automaticallyApply: true)
    }
}

private struct WorkspaceSidebar: View {
    @EnvironmentObject private var store: SiteStore
    @Binding var selection: SidebarItem
    @Binding var appearance: String
    @Binding var visible: Bool

    var body: some View {
        GeometryReader { proxy in
            let compact = proxy.size.height < 630
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 2) {
                    SidebarUpdateButton()
                    Spacer(minLength: 0)
                    WorkspaceIconButton(title: "Hide sidebar", icon: "sidebar.left") { visible = false }
                }
                .padding(.trailing, 4)
                .frame(height: compact ? 36 : 44)
                ScrollView {
                    VStack(alignment: .leading, spacing: compact ? 1 : 3) {
                        section("Workspace")
                        item(.sites, count: store.sites.count)
                        item(.projects, count: store.appProjects.count)
                        item(.tunnels, count: store.tunnelRoutes.count)
                        section("Tools").padding(.top, compact ? 12 : 23)
                        item(.dns)
                        item(.logs)
                    }
                    .padding(.top, compact ? 6 : 16)
                }
                .scrollBounceBehavior(.basedOnSize)
                SidebarServicesView(store: store, compact: compact)
                    .disabled(AppSettings.reviewDirectory != nil)
                Divider().padding(.vertical, compact ? 6 : 11)
                HStack(spacing: 4) {
                    item(.settings)
                    AppearanceControl(choice: $appearance)
                }
                .padding(.bottom, compact ? 7 : 12)
            }
            .environment(\.workspaceLayout, WorkspaceLayout(short: compact))
            .padding(.horizontal, 12)
            .background(Color.workspaceSidebar)
        }
    }

    private func section(_ title: String) -> some View {
        Text(title).font(.system(size: 12, weight: .medium)).foregroundStyle(Color.workspaceSecondary)
            .padding(.leading, 12).padding(.bottom, 5)
    }

    private func item(_ section: SidebarItem, count: Int? = nil) -> some View {
        SidebarButton(section: section, count: count, selection: $selection)
    }
}

private struct SidebarUpdateButton: View {
    @Environment(\.updateChecker) private var updateChecker
    @State private var hovered = false
    private static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String

    var body: some View {
        Button {
            updateChecker?.checkForUpdates()
        } label: {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable()
                        .frame(width: 26, height: 26)
                    title
                }
                .padding(.leading, 8)
                .fixedSize()
                title.padding(.leading, 12)
            }
            .frame(minHeight: 32)
            .contentShape(.rect)
        }
        .buttonStyle(HeaderStyle())
        .disabled(updateChecker == nil)
        .onHover { hovered = $0 }
        .accessibilityLabel("Check for Updates")
        .accessibilityValue(Self.version.map { "Nest \($0)" } ?? "Nest")
        .help(updateChecker == nil ? "Update checks are unavailable" : "Check for Updates")
    }

    private var title: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text("Nest").font(.system(size: 15, weight: .semibold))
            if let version = Self.version {
                Text(version)
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(Color.workspaceSecondary)
            }
            Image(systemName: "arrow.clockwise")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(hovered ? Color.primary : .workspaceSecondary)
                .opacity(updateChecker == nil ? 0 : 1)
        }
        .lineLimit(1)
    }

    /// Keep the app name and version legible when Sparkle disables manual checks.
    private struct HeaderStyle: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View {
            configuration.label.opacity(configuration.isPressed ? 0.65 : 1)
        }
    }
}

private struct SidebarButton: View {
    let section: SidebarItem
    let count: Int?
    @Binding var selection: SidebarItem
    @Environment(\.workspaceLayout) private var layout
    @State private var hovered = false

    var body: some View {
        let active = section == selection
        Button { selection = section } label: {
            HStack(spacing: 11) {
                Image(systemName: section.icon)
                    .font(.system(size: 16)).frame(width: 19)
                    .foregroundStyle(active ? Color.workspaceAccent : .workspaceSecondary)
                Text(section.rawValue).font(.system(size: 14, weight: active ? .semibold : .regular))
                Spacer(minLength: 0)
                if let count {
                    Text(count, format: .number).font(.system(size: 12)).monospacedDigit()
                        .foregroundStyle(active ? Color.workspaceAccent : .workspaceSecondary)
                }
            }
            .foregroundStyle(active ? Color.workspaceAccent : .primary)
            .frame(height: layout.short ? 32 : 39)
            .padding(.horizontal, 12)
            .background(active ? Color.workspaceSelection : Color.primary.opacity(hovered ? 0.045 : 0), in: .rect(cornerRadius: 10))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .accessibilityLabel(section.rawValue)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

private struct AppearanceControl: View {
    @Binding var choice: String
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        WorkspaceIconButton(title: scheme == .dark ? "Use light appearance" : "Use dark appearance",
                            icon: scheme == .dark ? "sun.max" : "moon") {
            choice = scheme == .dark ? "light" : "dark"
        }
        .padding(.trailing, 4)
        .contextMenu {
            Picker("Appearance", selection: $choice) {
                Text("Follow System").tag("system")
                Text("Light").tag("light")
                Text("Dark").tag("dark")
            }
            .pickerStyle(.inline)
        }
        .accessibilityAction(named: "Follow system appearance") { choice = "system" }
    }
}

private struct SidebarServicesView: View {
    @EnvironmentObject private var processController: ProcessController
    /// Read at action time only.
    let store: SiteStore
    let compact: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Services").font(.system(size: 12, weight: .medium)).foregroundStyle(Color.workspaceSecondary)
                .padding(.leading, 12).padding(.bottom, 5)
            serviceRow("FrankenPHP", running: processController.frankenphpRunning, error: processController.frankenphpError) {
                if processController.frankenphpRunning {
                    processController.stopFrankenPHP()
                } else {
                    processController.startFrankenPHP(store: store)
                }
            }
            serviceRow("Cloudflared", running: processController.cloudflaredRunning, error: processController.cloudflaredError) {
                if processController.cloudflaredRunning {
                    processController.stopCloudflared()
                } else {
                    processController.startCloudflared(store: store)
                }
            }
            serviceRow("MariaDB", running: processController.mariadbRunning, error: processController.mariadbError) {
                if processController.mariadbRunning {
                    processController.stopMariaDB()
                } else {
                    processController.startMariaDB(serverBinary: store.settings.runtimePaths.mariadbServer)
                }
            }
        }
    }

    private func serviceRow(_ name: String, running: Bool, error: String?, onToggle: @escaping () -> Void) -> some View {
        SidebarService(name: name, running: running, busy: processController.isServiceBusy(name),
                       error: error, toggle: onToggle).frame(height: compact ? 30 : 38)
    }
}

private struct SidebarService: View {
    let name: String
    let running: Bool
    let busy: Bool
    let error: String?
    let toggle: () -> Void
    @State private var showingError = false

    var body: some View {
        let action = "\(running ? "Stop" : "Start") \(name)"
        HStack(spacing: 9) {
            WorkspaceStatusDot(running: running)
            Text(name).font(.system(size: 13, weight: .medium)).lineLimit(1)
                .accessibilityValue(running ? "Running" : "Stopped")
            Spacer(minLength: 0)
            if let error {
                Button("Show \(name) error", systemImage: "exclamationmark.triangle.fill") { showingError = true }
                    .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.orange).help(error)
                    .popover(isPresented: $showingError) {
                        ScrollView { Text(error).textSelection(.enabled) }.frame(width: 325).frame(maxHeight: 205).padding()
                    }
            }
            if busy {
                ProgressView().controlSize(.small).frame(width: 24, height: 24)
            } else {
                Button(action: toggle) {
                    Image(systemName: running ? "stop.fill" : "play.fill")
                        .font(.system(size: 10)).frame(width: 24, height: 24)
                        .overlay { Circle().strokeBorder(Color.workspaceLine) }
                        .contentShape(.circle)
                }
                .buttonStyle(.plain).foregroundStyle(Color.workspaceSecondary)
                .accessibilityLabel(action).help(action)
            }
        }
        .padding(.leading, 13).padding(.trailing, 6)
    }
}

/// Present reviews from any section, including changes made in project and site forms.
private struct TunnelReviewPresenter: View {
    @EnvironmentObject private var store: SiteStore
    @EnvironmentObject private var controller: ProcessController

    var body: some View {
        Color.clear
            .sheet(item: Binding(get: { controller.tunnelReview }, set: { _ in })) { review in
                TunnelSyncPreviewView(preview: review.preview, onImport: { _ in
                    controller.importTunnelReview(review.id, store: store)
                }, onPublish: {
                    controller.approveTunnelReview(review.id, store: store)
                }, onCancel: {
                    controller.cancelTunnelReview(review.id)
                })
                .interactiveDismissDisabled()
            }
            .alert("Replace the existing Cloudflare config?",
                   isPresented: Binding(get: { controller.tunnelConflict != nil }, set: { _ in }),
                   presenting: controller.tunnelConflict) { conflict in
                Button("Replace", role: .destructive) { controller.replaceExistingTunnelConfiguration(conflict.id) }
                Button("Cancel", role: .cancel) { controller.cancelTunnelConflict(conflict.id) }
            } message: { conflict in
                Text(conflict.existing.summary + "\n\nTo keep them, cancel, then add those hostnames as routes in Nest or choose another config path in Settings → Cloudflare. If you replace the file, a copy stays in .nest-backups.")
            }
    }
}
