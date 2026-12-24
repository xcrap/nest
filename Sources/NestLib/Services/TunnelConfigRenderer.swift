import Foundation

public struct ResolvedTunnelRoute: Equatable {
    public var hostname: String
    public var service: String
    public var httpHostHeader: String
    public var noTLSVerify: Bool

    public init(hostname: String, service: String, httpHostHeader: String, noTLSVerify: Bool) {
        self.hostname = hostname
        self.service = service
        self.httpHostHeader = httpHostHeader
        self.noTLSVerify = noTLSVerify
    }
}

extension TunnelRoute {
    /// FrankenPHP listens on 8443, and macOS redirects 443 there.
    var usesFrankenPHP: Bool { originPort <= 0 || originPort == 443 || originPort == 8443 }
}

public struct TunnelConfigRenderer {
    public let settings: CloudflareSettings

    public init(settings: CloudflareSettings) {
        self.settings = settings
    }

    public func resolvedRoutes(
        routes: [TunnelRoute],
        sites: [Site],
        projects: [AppProject]
    ) -> [ResolvedTunnelRoute] {
        routes
            .filter(\.active)
            .compactMap { destination(for: $0, sites: sites, projects: projects) }
            .sorted { $0.hostname.localizedCaseInsensitiveCompare($1.hostname) == .orderedAscending }
    }

    /// The table and the generated ingress use the same effective destination.
    /// Disabled routes can also be inspected without enabling them.
    public func destination(for route: TunnelRoute, sites: [Site], projects: [AppProject]) -> ResolvedTunnelRoute? {
        switch route.kind {
        case .php:
            let site = route.linkMode == .manual ? nil : sites.first { $0.domain == route.linkedSiteDomain }
            let host = site?.domain ?? route.localDomain
            guard !host.isEmpty else { return nil }
            let port = route.originPort > 0 ? route.originPort : 443
            return ResolvedTunnelRoute(hostname: route.publicHostname, service: "https://localhost:\(port)",
                                       httpHostHeader: host, noTLSVerify: true)
        case .app:
            let project = route.linkMode == .manual ? nil : projects.first { $0.id == route.linkedProjectID }
            // The project's port may have changed since the route was saved, and another app may
            // use the old one now.
            if project == nil, route.linkMode != .manual, route.linkedProjectID?.isEmpty == false { return nil }
            let host = project?.hostname ?? route.localDomain
            let port = project?.port ?? route.originPort
            guard !host.isEmpty, port > 0 else { return nil }
            return ResolvedTunnelRoute(hostname: route.publicHostname, service: "http://localhost:\(port)",
                                       httpHostHeader: host, noTLSVerify: false)
        }
    }

    /// The turned-off site behind an enabled route. FrankenPHP answers a domain it does not serve
    /// with an empty HTTP 200, so a reachability check alone would report such a route as working.
    /// `unserved` holds the domains Caddy was seen not to serve: a site that is off in Nest can
    /// still come from an override, and one on another port doesn't go through FrankenPHP at all.
    public func turnedOffSite(for route: TunnelRoute, sites: [Site], projects: [AppProject], unserved: Set<String>) -> Site? {
        guard route.active, route.kind == .php, route.usesFrankenPHP,
              let host = destination(for: route, sites: sites, projects: projects)?.httpHostHeader,
              unserved.contains(host),
              !projects.contains(where: { $0.localDomain == host }) else { return nil }
        let matches = sites.filter { $0.domain == host }
        return matches.contains { $0.status == .running } ? nil : matches.first
    }

    public func validationIssues(
        routes: [TunnelRoute],
        sites: [Site],
        projects: [AppProject]
    ) -> [String] {
        var issues = NestValidation.cloudflareSettingsIssues(settings)
        let activeRoutes = routes.filter(\.active)
        let resolved = resolvedRoutes(routes: routes, sites: sites, projects: projects)
        let resolvedHosts = Set(resolved.map(\.hostname))

        for route in activeRoutes {
            for issue in NestValidation.tunnelRouteIssues(route) {
                issues.append("\(route.publicHostname): \(issue)")
            }

            if !resolvedHosts.contains(route.publicHostname) {
                issues.append("\(route.publicHostname): Route has no resolvable local origin.")
            }
        }

        for route in resolved {
            issues.append(contentsOf: NestValidation.domainIssues(route.hostname, field: "\(route.hostname) public hostname"))
            issues.append(contentsOf: NestValidation.domainIssues(route.httpHostHeader, field: "\(route.hostname) host header"))

            if NestValidation.containsControlCharacters(route.service) {
                issues.append("\(route.hostname): Service cannot contain control characters.")
            }
        }

        return issues
    }

    /// Recognizes a file written by a version of Nest that kept no record of its own output.
    public static func isGenerated(_ text: String) -> Bool {
        let route = #"  - hostname: .*\n    service: .*\n    originRequest:\n(      noTLSVerify: true\n)?      httpHostHeader: .*\n\n"#
        let pattern = #"\Atunnel: .*\ncredentials-file: .*\n(protocol: http2\n)?\ningress:\n("# + route + #")*  - service: http_status:404\n?\z"#
        return text.range(of: pattern, options: .regularExpression) != nil
    }

    public func render(
        routes: [TunnelRoute],
        sites: [Site],
        projects: [AppProject]
    ) -> String {
        var lines: [String] = []
        lines.append("tunnel: \(NestValidation.yamlScalar(settings.tunnelName))")
        lines.append("credentials-file: \(NestValidation.yamlScalar(settings.credentialsFilePath))")
        lines.append("protocol: http2")
        lines.append("")
        lines.append("ingress:")

        for route in resolvedRoutes(routes: routes, sites: sites, projects: projects) {
            lines.append("  - hostname: \(NestValidation.yamlScalar(route.hostname))")
            lines.append("    service: \(NestValidation.yamlScalar(route.service))")
            lines.append("    originRequest:")
            if route.noTLSVerify {
                lines.append("      noTLSVerify: true")
            }
            lines.append("      httpHostHeader: \(NestValidation.yamlScalar(route.httpHostHeader))")
            lines.append("")
        }

        lines.append("  - service: http_status:404")
        return lines.joined(separator: "\n")
    }
}
