import SwiftUI

public struct TunnelsView: View {
    @EnvironmentObject private var store: SiteStore
    @EnvironmentObject private var processController: ProcessController

    private enum Sheet: Identifiable {
        case form(TunnelFormMode), explain(TunnelRoute)

        var id: String {
            switch self {
            case .form(let mode): "form:" + mode.id
            case .explain(let route): "explain:" + route.id
            }
        }
    }

    @State private var sheet: Sheet?
    @State private var routePendingDeletion: TunnelRoute?
    @State private var searchText = ""
    @State private var filter = "All"
    @Environment(\.workspaceLayout) private var layout

    public init() {}

    private var renderer: TunnelConfigRenderer { TunnelConfigRenderer(settings: store.settings.cloudflareSettings) }

    private func origin(_ route: TunnelRoute) -> ResolvedTunnelRoute? {
        renderer.destination(for: route, sites: store.sites, projects: store.appProjects)
    }

    private func owner(_ route: TunnelRoute) -> String {
        if let project = store.project(id: route.linkedProjectID) { return project.name }
        if let domain = route.linkedSiteDomain, let site = store.site(forDomain: domain) { return site.name }
        return "Manual"
    }

    private func documentRoot(_ route: TunnelRoute) -> String? {
        if let project = store.project(id: route.linkedProjectID) {
            return (project.directory as NSString).appendingPathComponent("public")
        }
        return route.linkedSiteDomain.flatMap { store.site(forDomain: $0)?.resolvedDocumentRoot }
    }

    private var filteredRoutes: [TunnelRoute] {
        let sorted = store.tunnelRoutes.filter { filter == "All" || $0.active == (filter == "Enabled") }.sorted { $0.publicHostname.localizedCaseInsensitiveCompare($1.publicHostname) == .orderedAscending }
        if searchText.isEmpty { return sorted }
        let q = searchText.lowercased()
        return sorted.filter {
            let destination = origin($0)
            return [$0.publicHostname, owner($0), destination?.service ?? "", destination?.httpHostHeader ?? ""]
                .contains { $0.localizedCaseInsensitiveContains(q) }
        }
    }

    /// Whatever can change which turned-off sites Caddy serves.
    private var unservedInput: [String] {
        store.sites.filter { $0.status != .running }.map(\.domain)
            + [processController.caddyApplyState.label, String(processController.frankenphpRunning)]
    }

    private var activeCount: Int {
        store.tunnelRoutes.filter(\.active).count
    }

    public var body: some View {
        let routes = filteredRoutes
        VStack(spacing: 0) {
            toolbar
            if processController.needsDNSRefresh || processController.refreshingDNS || processController.dnsRefreshError != nil {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Public DNS is ready, but this Mac cannot find the address.").font(.callout)
                        Text(processController.dnsRefreshError ?? "Refresh the Mac’s DNS cache, then Nest will check again. macOS will ask for an administrator password.")
                            .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    Spacer()
                    Button(processController.refreshingDNS ? "Refreshing…" : "Refresh Mac DNS") {
                        processController.refreshMacDNS(routes: store.tunnelRoutes)
                    }.disabled(processController.refreshingDNS)
                }.padding(12).background(Color.orange.opacity(0.08))
            }

            VStack(spacing: 0) {
                if store.tunnelRoutes.isEmpty {
                    emptyState
                } else if routes.isEmpty {
                    if searchText.isEmpty {
                        ContentUnavailableView("No \(filter.lowercased()) routes", systemImage: "network")
                    } else {
                        ContentUnavailableView.search(text: searchText)
                    }
                } else {
                    let cloudflaredBusy = processController.isServiceBusy("Cloudflared")
                    WorkspaceColumns(primary: "Public hostname", secondary: "Destination")
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(routes) { route in
                                // Rows get plain values and are Equatable, so "Check All" re-renders
                                // only the row whose health changed instead of every row per update.
                                TunnelRouteRow(
                                    route: route,
                                    origin: origin(route),
                                    owner: owner(route),
                                    documentRoot: documentRoot(route),
                                    turnedOffSite: renderer.turnedOffSite(for: route, sites: store.sites, projects: store.appProjects,
                                                                          unserved: processController.unservedDomains)?.name,
                                    health: processController.routeHealth[route.id],
                                    connectorStopped: processController.hasServiceStatus && !processController.cloudflaredRunning,
                                    cloudflaredBusy: cloudflaredBusy,
                                    onSetActive: { setActive(route, $0) },
                                    onCheck: { processController.checkRoute(route) },
                                    onExplain: { sheet = .explain(route) },
                                    onEdit: { sheet = .form(.edit(route)) },
                                    onDelete: { routePendingDeletion = route }
                                )
                                .equatable()
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            tunnelStatus
        }
        .allowsHitTesting(sheet == nil)
        .sheet(item: $sheet) { item in
            switch item {
            case .form(let mode): TunnelFormSheet(mode: mode)
            case .explain(let route): RouteExplanationView(hostname: route.publicHostname)
            }
        }
        .task(id: unservedInput) { await processController.refreshUnservedDomains(sites: store.sites) }
        .task(id: processController.cloudflaredRunning) {
            guard AppSettings.reviewDirectory == nil, processController.cloudflaredRunning else { return }
            for route in store.tunnelRoutes where route.active && processController.routeHealth[route.id] == nil {
                // The connector may still be registering.
                processController.checkRoute(route, retry: true)
            }
        }
        .alert(
            "Delete Tunnel Route?",
            isPresented: .init(
                get: { routePendingDeletion != nil },
                set: { if !$0 { routePendingDeletion = nil } }
            ),
            actions: {
                Button("Delete", role: .destructive) {
                    if let routePendingDeletion {
                        store.deleteTunnelRoute(id: routePendingDeletion.id)
                    }
                    routePendingDeletion = nil
                }
                Button("Cancel", role: .cancel) {
                    routePendingDeletion = nil
                }
            },
            message: {
                if let routePendingDeletion {
                    Text("Remove \(routePendingDeletion.publicHostname) from tunnel configuration.")
                }
            }
        )
    }

    private func setActive(_ route: TunnelRoute, _ active: Bool) {
        var updated = route
        updated.active = active
        store.updateTunnelRoute(updated)
    }

    private var toolbar: some View {
        VStack(spacing: 0) {
            WorkspaceHeading(title: "Tunnels", summary: "\(activeCount) of \(store.tunnelRoutes.count) enabled") {
                WorkspaceSearch(placeholder: "Search tunnels", text: $searchText)
                Button("Add Route", systemImage: "plus") { sheet = .form(.add) }
                    .buttonStyle(WorkspaceButtonStyle(primary: true))
                    .keyboardShortcut("n", modifiers: .command)
            }
            HStack(spacing: 12) {
                WorkspaceTabs(options: ["All", "Enabled", "Disabled"], selection: $filter)
                Spacer(minLength: 0)
                if store.settings.cloudflareSettings.hasAPIConfiguration {
                    Button("Preview Sync", systemImage: "eye") { processController.previewTunnels(store: store) }
                        .buttonStyle(WorkspaceButtonStyle())
                        .disabled(processController.isServiceBusy("Cloudflared") || store.tunnelConfigurationError != nil)
                }
                WorkspaceIconButton(title: "Check all enabled routes", icon: "arrow.clockwise") {
                    for route in store.tunnelRoutes where route.active { processController.checkRoute(route) }
                }
                .disabled(activeCount == 0 || AppSettings.reviewDirectory != nil)
            }
            .padding(.horizontal, layout.inset)
        }
    }

    private var tunnelStatus: some View {
        let api = store.settings.cloudflareSettings.hasAPIConfiguration
        let state = processController.tunnelApplyState
        let stale: Bool
        switch state {
        case .pending: stale = true
        case .failed: stale = processController.hasUnpublishedRoutes
        default: stale = processController.hasUnpublishedRoutes && !state.isBusy
        }
        let note = stale ? "Previous routes may still be live. Sync to apply saved changes."
            : api ? nil : "Changes apply to the local connector only."
        return WorkspaceStatus(state: state, note: note) {
            Button("Sync Now", systemImage: "arrow.triangle.2.circlepath") {
                processController.syncTunnels(store: store)
            }
            .disabled(processController.isServiceBusy("Cloudflared") || store.tunnelConfigurationError != nil || AppSettings.reviewDirectory != nil)
        }
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("No tunnel routes yet", systemImage: "network")
        } description: {
            Text("Connect a public hostname to a local site or project.")
        } actions: {
            Button("Add Route") { sheet = .form(.add) }
                .buttonStyle(WorkspaceButtonStyle())
        }
    }
}

// MARK: - Tunnel Route Row

private struct TunnelRouteRow: View, Equatable {
    let route: TunnelRoute
    let origin: ResolvedTunnelRoute?
    let owner: String
    let documentRoot: String?
    let turnedOffSite: String?
    let health: RouteHealth?
    let connectorStopped: Bool
    let cloudflaredBusy: Bool
    let onSetActive: (Bool) -> Void
    let onCheck: () -> Void
    let onExplain: () -> Void
    let onEdit: () -> Void
    let onDelete: () -> Void

    @Environment(\.workspaceLayout) private var layout

    static func == (lhs: TunnelRouteRow, rhs: TunnelRouteRow) -> Bool {
        lhs.route == rhs.route && lhs.origin == rhs.origin && lhs.owner == rhs.owner
            && lhs.documentRoot == rhs.documentRoot && lhs.turnedOffSite == rhs.turnedOffSite && lhs.health == rhs.health
            && lhs.connectorStopped == rhs.connectorStopped && lhs.cloudflaredBusy == rhs.cloudflaredBusy
    }

    var body: some View {
        WorkspaceRow {
            HStack(spacing: 12) {
                WorkspaceIdentity(name: route.publicHostname, subtitle: owner == "Manual" ? "Manual \(route.kind.rawValue.uppercased())" : owner,
                                  iconName: owner == "Manual" ? route.publicHostname : owner, documentRoot: documentRoot)
                VStack(alignment: .leading, spacing: 4) {
                    Text(origin?.service ?? "Missing destination")
                        .font(.system(size: 13)).monospacedDigit().lineLimit(1).truncationMode(.middle)
                    Text("Host \(origin?.httpHostHeader ?? route.localDomain)")
                        .font(.system(size: 12)).foregroundStyle(Color.workspaceSecondary).lineLimit(1).truncationMode(.middle)
                    if let turnedOffSite {
                        Text("\(turnedOffSite) is off • turn it on in Sites")
                            .font(.system(size: 12)).foregroundStyle(Color.workspaceOrange).lineLimit(2)
                            .help("FrankenPHP does not serve a site that is turned off, so visitors get a blank page.")
                    } else if let health {
                        Text(health.label).font(.system(size: 12)).foregroundStyle(healthColor)
                            .lineLimit(2).help(health.label)
                    } else if route.active && connectorStopped {
                        Text("Tunnel is stopped").font(.system(size: 12)).foregroundStyle(Color.workspaceSecondary)
                    }
                }
                .help("\(owner)\n\(origin?.service ?? "Missing destination")\nHost \(origin?.httpHostHeader ?? route.localDomain)")
                .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: layout.compact ? 1 : 6) {
                    WorkspaceIconButton(title: "Explain Route for \(route.publicHostname)", icon: "info.circle", action: onExplain)
                    WorkspaceIconButton(title: "Edit \(route.publicHostname)", icon: "pencil", action: onEdit)
                    WorkspaceMenu(title: "Actions for \(route.publicHostname)") { routeActions }
                }
                .frame(width: layout.actionsWidth, alignment: .trailing)

                Toggle("Enable \(route.publicHostname)", isOn: Binding(get: { route.active }, set: onSetActive))
                    .labelsHidden().toggleStyle(.workspaceSwitch).controlSize(.small)
                    .disabled(cloudflaredBusy)
                    .frame(width: layout.controlWidth, alignment: .trailing)
            }
            .padding(.vertical, 9)
        }
        .contextMenu { routeActions }
    }

    private var healthColor: Color {
        switch health {
        case .reachable: return .workspaceGreen
        case .checking, .none: return .workspaceSecondary
        default: return .workspaceOrange
        }
    }

    @ViewBuilder private var routeActions: some View {
        Button("Explain Route…", action: onExplain)
        Button("Check Reachability", action: onCheck)
            .disabled(!route.active || health == .checking || AppSettings.reviewDirectory != nil)
        Button("Edit Route…", action: onEdit)
        Button(route.active ? "Disable" : "Enable") { onSetActive(!route.active) }
            .disabled(cloudflaredBusy)
        Divider()
        Button("Delete Route…", role: .destructive, action: onDelete)
    }
}
