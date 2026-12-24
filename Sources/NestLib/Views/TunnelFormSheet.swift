import SwiftUI

public enum TunnelFormMode: Identifiable {
    case add
    case edit(TunnelRoute)

    public var id: String {
        switch self {
        case .add: return "add"
        case .edit(let route): return route.id
        }
    }
}

public struct TunnelFormSheet: View {
    @EnvironmentObject var store: SiteStore
    @Environment(\.dismiss) private var dismiss

    public let mode: TunnelFormMode

    @State private var kind: TunnelRouteKind = .php
    @State private var subdomain = ""
    @State private var publicDomain = ""
    @State private var localDomain = ""
    @State private var originPort = "443"
    @State private var linkedSiteDomain = ""
    @State private var linkedProjectID = ""
    @State private var active = true
    @State private var errorMessage: String?
    /// The configured Cloudflare zone, once known; hostnames outside it cannot be published.
    @State private var zoneName: String?

    public init(mode: TunnelFormMode) {
        self.mode = mode
    }

    private var isEditing: Bool {
        if case .edit = mode { return true }
        return false
    }

    @FocusState private var focusedField: Field?
    private enum Field: Hashable { case subdomain, publicDomain, localDomain, originPort }

    private var canSave: Bool {
        !subdomain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            !publicDomain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            !localDomain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var syncDetail: String {
        if store.settings.cloudflareSettings.hasAPIConfiguration {
            return "Saving syncs active routes and DNS with Cloudflare. You can review replacements before publishing."
        }
        return "Saving applies routes to the local connector. Connect Cloudflare to sync DNS and publish changes."
    }

    public var body: some View {
        WorkspaceForm(
            title: isEditing ? "Edit Tunnel Route" : "New Tunnel Route",
            icon: "network",
            detail: syncDetail,
            actionTitle: isEditing ? "Save Changes" : "Add Route",
            canSave: canSave,
            error: errorMessage,
            cancel: { dismiss() },
            save: save
        ) {
            HStack(alignment: .bottom, spacing: 24) {
                WorkspaceFormField(title: "Route Type") {
                    WorkspaceTabs(options: ["PHP", "App"], selection: Binding(
                        get: { kind == .php ? "PHP" : "App" },
                        set: { title in
                            if let next = TunnelRouteKind.allCases.first(where: { ($0 == .php) == (title == "PHP") }), next != kind { changeKind(to: next) }
                        }
                    ))
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("Route type")
                }
                Toggle("Active", isOn: $active)
                    .toggleStyle(.workspaceSwitch)
                    .fixedSize()
                    .padding(.bottom, 4)
            }

            HStack(spacing: 16) {
                WorkspaceFormField(title: "Subdomain") {
                    WorkspaceFormInput(title: "Subdomain", text: $subdomain, prompt: "app",
                                       focus: $focusedField, field: .subdomain)
                }
                .frame(width: 174)
                WorkspaceFormField(title: "Public Domain") {
                    WorkspaceFormInput(title: "Public domain", text: $publicDomain, prompt: zoneName ?? "example.com",
                                       focus: $focusedField, field: .publicDomain)
                }
            }

            if let zoneIssue = currentZoneIssue, zoneIssue != errorMessage {
                WorkspaceFormNotice(message: zoneIssue)
            }

            linkedOrigin

            HStack(spacing: 16) {
                let hostTitle = kind == .php ? "Local Domain" : "Host Header"
                let portTitle = kind == .php ? "HTTPS Port" : "Port"
                WorkspaceFormField(title: hostTitle) {
                    WorkspaceFormInput(title: hostTitle, text: $localDomain, prompt: kind == .php ? "mysite.test" : "app.example.com",
                                       focus: $focusedField, field: .localDomain)
                        .disabled(!linkedSiteDomain.isEmpty || !linkedProjectID.isEmpty)
                }

                WorkspaceFormField(title: portTitle) {
                    WorkspaceFormInput(title: portTitle, text: $originPort, prompt: kind == .php ? "443" : "3999",
                                       focus: $focusedField, field: .originPort)
                        .disabled(!linkedProjectID.isEmpty)
                }
                .frame(width: 120)
            }
        }
        .onAppear {
            populate()
            focusedField = .subdomain
        }
        .task { await loadZoneName() }
    }

    @ViewBuilder private var linkedOrigin: some View {
        if kind == .php {
            WorkspaceFormField(title: "Linked Site") {
                Picker("Linked Site", selection: $linkedSiteDomain) {
                    Text("Manual").tag("")
                    ForEach(store.sites.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }) { site in
                        Text(site.domain).tag(site.domain)
                    }
                }
                .labelsHidden()
                .controlSize(.large)
                .onChange(of: linkedSiteDomain) {
                    if let site = store.sites.first(where: { $0.domain == linkedSiteDomain }) {
                        localDomain = site.domain
                    }
                }
            }
        } else {
            WorkspaceFormField(title: "Linked Project") {
                Picker("Linked Project", selection: $linkedProjectID) {
                    Text("Manual").tag("")
                    ForEach(store.appProjects.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }) { project in
                        Text(project.name).tag(project.id)
                    }
                }
                .labelsHidden()
                .controlSize(.large)
                .onChange(of: linkedProjectID) {
                    if let project = store.appProjects.first(where: { $0.id == linkedProjectID }) {
                        localDomain = project.hostname
                        originPort = "\(project.port)"
                    }
                }
            }
        }
    }

    private var candidateHostname: String {
        let normalizedSubdomain = subdomain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return "\(normalizedSubdomain).\(NestValidation.normalizedDomain(publicDomain))"
    }

    /// Shown as soon as the domain is typed, not only on save.
    private var currentZoneIssue: String? {
        guard let zoneName, !NestValidation.normalizedDomain(publicDomain).isEmpty,
              !subdomain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return CloudflareService.zoneIssue(hostname: candidateHostname, zone: zoneName)
    }

    /// One cached lookup per zone; without API access, or when the token cannot read the zone,
    /// the form shows no zone warning (publishing then skips the zone check too).
    private func loadZoneName() async {
        let settings = store.settings.cloudflareSettings
        guard AppSettings.reviewDirectory == nil, settings.hasAPIConfiguration else { return }
        if let cached = CloudflareService.cachedZoneName(zoneId: settings.zoneId) {
            applyZoneName(cached)
            return
        }
        guard let fetched = try? await CloudflareService.zoneName(settings: settings) else { return }
        applyZoneName(fetched)
    }

    private func applyZoneName(_ name: String) {
        zoneName = name
        // A first route has no domain to suggest yet: the zone is the only one Nest can publish.
        if case .add = mode, publicDomain.isEmpty { publicDomain = name }
    }

    /// Links, host and port from the other route type are never valid for the new one
    /// (e.g. a PHP route's 443 would send an app route to Caddy's TLS port).
    private func changeKind(to newKind: TunnelRouteKind) {
        guard newKind != kind else { return }
        kind = newKind
        linkedSiteDomain = ""
        linkedProjectID = ""
        localDomain = ""
        originPort = newKind == .php ? "443" : ""
    }

    private func populate() {
        switch mode {
        case .add:
            // Default to the domain the user already routes most, not a fixed one.
            let counts = Dictionary(grouping: store.tunnelRoutes.map(\.publicDomain).filter { !$0.isEmpty }, by: { $0 })
            if let mostUsed = counts.max(by: { $0.value.count < $1.value.count })?.key { publicDomain = mostUsed }
        case .edit(let route):
            kind = route.kind
            subdomain = route.subdomain
            publicDomain = route.publicDomain
            let project = store.project(id: route.linkedProjectID)
            localDomain = project?.hostname ?? route.linkedSiteDomain ?? route.localDomain
            originPort = "\(project?.port ?? route.originPort)"
            linkedSiteDomain = route.linkedSiteDomain ?? ""
            linkedProjectID = route.linkedProjectID ?? ""
            active = route.active
        }
    }

    private func save() {
        errorMessage = nil
        guard let parsedPort = Int(originPort), parsedPort > 0 else {
            errorMessage = "Port must be a valid number."
            return
        }

        let normalizedSubdomain = subdomain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedPublicDomain = NestValidation.normalizedDomain(publicDomain)
        let normalizedLocalDomain = NestValidation.normalizedDomain(localDomain)
        let hostname = "\(normalizedSubdomain).\(normalizedPublicDomain)"
        let linkMode: TunnelLinkMode = linkedSiteDomain.isEmpty && linkedProjectID.isEmpty ? .manual : .linked
        let candidate = TunnelRoute(
            id: mode.id,
            kind: kind,
            subdomain: normalizedSubdomain,
            publicDomain: normalizedPublicDomain,
            localDomain: normalizedLocalDomain,
            originPort: parsedPort,
            active: active,
            linkedSiteDomain: linkedSiteDomain.isEmpty ? nil : linkedSiteDomain,
            linkedProjectID: linkedProjectID.isEmpty ? nil : linkedProjectID,
            linkMode: linkMode
        )

        let issues = NestValidation.tunnelRouteIssues(candidate)
        guard issues.isEmpty else {
            errorMessage = issues.joined(separator: " ")
            return
        }

        // Inactive routes publish no DNS, so a misplaced route can still be switched off or fixed later.
        if active, let zoneName, let zoneIssue = CloudflareService.zoneIssue(hostname: hostname, zone: zoneName) {
            errorMessage = zoneIssue
            return
        }

        let duplicate = store.tunnelRoutes.contains {
            $0.publicHostname == hostname && $0.id != mode.id
        }
        if duplicate {
            errorMessage = "A tunnel route for '\(hostname)' already exists."
            return
        }

        var savedRoute = candidate
        switch mode {
        case .add:
            savedRoute.id = UUID().uuidString
            store.addTunnelRoute(savedRoute)
        case .edit(let route):
            savedRoute.createdAt = route.createdAt
            store.updateTunnelRoute(savedRoute)
        }

        if let error = store.saveError(.tunnelRoutes) {
            errorMessage = error
        } else {
            dismiss()
        }
    }
}
