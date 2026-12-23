import Foundation
import Darwin

/// A snapshot for both the sheet and nestctl. Saved intent and observations stay separate:
/// a disabled site can still be served by an override or by an older active configuration.
public struct RouteExplanation: Sendable {
    public struct Row: Sendable {
        public let label: String
        public let detail: String
        public let warning: Bool
    }

    public let hostname: String
    public let rows: [Row]
    public var text: String {
        ([hostname] + rows.map { "\($0.label)\n  " + $0.detail.replacingOccurrences(of: "\n", with: "\n  ") })
            .joined(separator: "\n\n")
    }

    /// The inputs a fixture can substitute without a Caddy instance or any real processes.
    public struct Observation {
        let servers: Data?
        let overrides: [String: String]?
        let listeners: ([Int]) throws -> [Int: [String]]

        public init(servers: Data?, overrides: [String: String]?,
                    listeners: @escaping ([Int]) throws -> [Int: [String]]) {
            self.servers = servers
            self.overrides = overrides
            self.listeners = listeners
        }
    }

    @MainActor
    public static func inspect(hostname: String, store: SiteStore) async throws -> RouteExplanation {
        let issues = NestValidation.domainIssues(hostname, field: "Domain")
        guard issues.isEmpty else { throw ConfigurationFailure(issues.joined(separator: " ")) }
        let sites = store.sites, projects = store.appProjects, routes = store.tunnelRoutes
        let config = store.settings.caddyConfigDirectory
        let storageError = store.tunnelConfigurationError
        let reviewing = AppSettings.reviewDirectory != nil
        return await BlockingWork.run(qos: .userInitiated) {
            RouteExplanation(hostname: hostname, sites: sites, projects: projects, routes: routes,
                             observation: reviewing ? nil : liveObservation(config: config),
                             storageError: storageError)
        }
    }

    public init(hostname: String, sites: [Site], projects: [AppProject], routes: [TunnelRoute],
                observation: Observation?, storageError: String? = nil) {
        let host = NestValidation.normalizedDomain(hostname)
        self.hostname = host
        var rows: [Row] = []
        func add(_ label: String, _ detail: String, warning: Bool = false) {
            rows.append(Row(label: label, detail: detail, warning: warning))
        }
        if let storageError { add("Storage", storageError, warning: true) }

        let tunnel = routes.first { $0.publicHostname == host }
        let project: AppProject?
        let domain: String?
        if let tunnel, tunnel.kind == .php {
            project = nil
            domain = tunnel.linkMode == .manual ? tunnel.localDomain : (tunnel.linkedSiteDomain ?? tunnel.localDomain)
        } else if let tunnel {
            project = tunnel.linkMode == .manual ? nil : projects.first { $0.id == tunnel.linkedProjectID }
            domain = project?.localDomain
        } else {
            project = projects.first { $0.localDomain == host }
                ?? (sites.contains { $0.domain == host } ? nil : projects.first { $0.hostname == host })
            domain = project == nil ? host : project?.localDomain
        }
        let site = sites.first { $0.domain == domain }
        let expected = project.map { "127.0.0.1:\($0.port)" } ?? site?.resolvedDocumentRoot
        var ports = Set<Int>()
        if let route = tunnel {
            let renderer = TunnelConfigRenderer(settings: CloudflareSettings())
            if let origin = renderer.destination(for: route, sites: sites, projects: projects) {
                if route.kind == .php { ports.insert(route.originPort == 443 ? 8443 : route.originPort) }
                add("Tunnel origin", "\(origin.service)\nHost \(origin.httpHostHeader)")
            } else {
                add("Tunnel origin", "Missing local destination", warning: true)
            }
        }
        if let project {
            add("Project", "\(project.name)\n\(project.directory)")
            add("Saved origin", "127.0.0.1:\(project.port)")
            ports.insert(project.port)
            let shared = projects.filter { $0.id != project.id && $0.port == project.port }
            if !shared.isEmpty {
                add("Shared port", "Also used by " + shared.map(\.name).joined(separator: ", "), warning: true)
            }
        }
        if let site {
            let publicButOff = tunnel?.active == true && site.status != .running
            add("Site", "\(site.name) (\(site.status == .running ? "enabled" : "disabled"))"
                + (publicButOff ? "\nWhile it is off, its public address can show a blank page. Turn it on in Sites." : ""), warning: publicButOff)
            add("Document root", site.resolvedDocumentRoot)
        }
        if project == nil && site == nil {
            if let tunnel, tunnel.kind == .app {
                add("Saved owner", "Manual app origin")
                ports.insert(tunnel.originPort)
            } else {
                add("Saved owner", "No matching site or project", warning: true)
            }
        }
        if let domain, domain != host { add("Local domain", domain) }
        if project != nil && domain == nil { add("Local domain", "No .test domain configured") }

        if let observation {
            if let domain, !domain.isEmpty {
                let enabled = project != nil || site?.status == .running
                if let active = Self.activeRoute(host: domain, servers: observation.servers) {
                    if !active.found {
                        add("Active Caddy", "No matching host rule for \(domain)", warning: enabled)
                    } else {
                        let targets = active.roots.sorted().map { "Root \($0)" } +
                            active.upstreams.sorted().map { "Proxy to \($0)" }
                        add("Active Caddy", targets.isEmpty ? "Host rule with a custom handler" : targets.joined(separator: "\n"))
                        if !enabled && site != nil {
                            add("Difference", "Caddy still serves this disabled site’s domain.", warning: true)
                        } else if let expected, enabled,
                                  !(project == nil ? active.roots : active.upstreams).contains(expected) {
                            add("Difference", "Caddy does not show the saved destination. Check overrides and apply status.", warning: true)
                        }
                        for upstream in active.upstreams {
                            if let url = URLComponents(string: "http://" + upstream),
                               ["127.0.0.1", "localhost", "[::1]"].contains(url.host ?? ""),
                               let port = url.port { ports.insert(port) }
                        }
                    }
                } else {
                    add("Active Caddy", "Could not read the local Caddy admin API.", warning: true)
                }
                if let files = observation.overrides {
                    let references = Self.overrides(for: domain, files: files)
                    add("Override references", references.isEmpty ? "None found" : references.joined(separator: "\n"))
                } else {
                    add("Override references", "Could not read the overrides directory.", warning: true)
                }
                if site != nil { ports.insert(8443) }
            }
            if !ports.isEmpty {
                do {
                    let listeners = try observation.listeners(ports.sorted())
                    for port in ports.sorted() {
                        let names = listeners[port] ?? []
                        add("TCP \(port)", names.isEmpty ? "No visible listener" : names.joined(separator: "\n"), warning: names.isEmpty)
                    }
                } catch { add("Listeners", error.localizedDescription, warning: true) }
            }
        } else {
            add("Fixture", "Live Caddy, override and process checks are disabled.")
        }

        let related = routes.filter { route in
            if route.publicHostname == host { return true }
            if route.kind == .php {
                return domain != nil && (route.linkedSiteDomain ?? route.localDomain) == domain
            }
            guard let project else { return false }
            return route.linkedProjectID == project.id
        }
        let publicHosts = related.map { "\($0.publicHostname) (\($0.active ? "enabled" : "disabled"))" }.sorted()
        add("Saved public routes", publicHosts.isEmpty ? "None" : publicHosts.joined(separator: "\n"))
        self.rows = rows
    }

    private static func liveObservation(config: String) -> Observation {
        // Never send the user's hostname anywhere. Fetch only local HTTP server configuration.
        let result = SystemProcess.capture("/usr/bin/curl", arguments: [
            "-q", "--silent", "--fail", "--ipv4", "--noproxy", "*", "--max-time", "2",
            "http://localhost:2019/config/apps/http/servers/"
        ], timeout: 3)
        return Observation(servers: result.status == 0 ? Data(result.output.utf8) : nil,
                           overrides: try? overrideFiles(config: config)) { ports in
            try PortInspector.checkedListeningSockets(ports: ports).mapValues { pids in
                pids.sorted().map { pid in
                    var buffer = [CChar](repeating: 0, count: 1024)
                    let length = buffer.withUnsafeMutableBytes { proc_name(pid, $0.baseAddress, UInt32($0.count)) }
                    let name = length > 0 ? String(cString: buffer) : "Unknown process"
                    return "\(name) (PID \(pid))"
                }
            }
        }
    }

    private static func overrideFiles(config: String) throws -> [String: String] {
        let directory = URL(fileURLWithPath: config).appendingPathComponent("overrides")
        let manager = FileManager.default
        if !manager.fileExists(atPath: directory.path) { return [:] }
        let files = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey],
                                                    options: [.skipsHiddenFiles])
        var result: [String: String] = [:]
        for file in files where file.pathExtension == "caddy" {
            guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            result[file.path] = try String(contentsOf: file, encoding: .utf8)
        }
        return result
    }

    /// List references, not presumed conflicts. A host in an override may be a matcher or an
    /// upstream. Do not copy entire lines, which can include unrelated configuration or secrets.
    private static func overrides(for host: String, files: [String: String]) -> [String] {
        var references: [String] = []
        let separators = CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\"'\u{60},:/{}"))
        for path in files.keys.sorted() where path.hasSuffix(".caddy") {
            let lines = (files[path] ?? "").split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            for (index, line) in lines.enumerated() {
                let tokens = line.prefix { $0 != "#" }.lowercased().components(separatedBy: separators)
                if tokens.contains(where: { Self.matches($0, host: host) }) {
                    references.append("\(path):\(index + 1)")
                }
            }
        }
        return references
    }

    private static func matches(_ pattern: String, host: String) -> Bool {
        let normalized = NestValidation.normalizedDomain(pattern)
        return normalized == host || (normalized.hasPrefix("*.") &&
            normalized.dropFirst(2) == host.split(separator: ".", maxSplits: 1).last)
    }

    private struct ActiveRoute {
        var found = false
        var roots = Set<String>()
        var upstreams = Set<String>()
    }

    /// Walk only HTTP route and handler nodes. In particular, never pick up a sibling
    /// domain's document root or a different service's upstream in the same server.
    private static func activeRoute(host: String, servers: Data?) -> ActiveRoute? {
        typealias Object = [String: Any]
        guard let servers, let json = (try? JSONSerialization.jsonObject(with: servers)) as? [String: Object] else { return nil }
        var active = ActiveRoute()
        func visit(_ node: Object, matched: Bool) {
            let hosts = (node["match"] as? [Object] ?? []).flatMap { $0["host"] as? [String] ?? [] }
            if !hosts.isEmpty && !hosts.contains(where: { matches($0, host: host) }) { return }
            let applies = matched || !hosts.isEmpty
            if applies {
                active.found = true
                if let root = node["root"] as? String { active.roots.insert(root) }
                if node["handler"] as? String == "reverse_proxy" {
                    for upstream in node["upstreams"] as? [Object] ?? [] {
                        if let dial = upstream["dial"] as? String { active.upstreams.insert(dial) }
                    }
                }
            }
            for child in (node["routes"] as? [Object] ?? []) + (node["handle"] as? [Object] ?? []) {
                visit(child, matched: applies)
            }
        }
        for server in json.values { visit(server, matched: false) }
        return active
    }
}
