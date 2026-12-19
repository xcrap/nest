import Foundation

public struct MindImportPayload {
    public var sourceDirectory: URL
    public var cloudflareSettings: CloudflareSettings
    public var projects: [AppProject]
    public var tunnelRoutes: [TunnelRoute]
    public var warnings: [String]

    public init(
        sourceDirectory: URL,
        cloudflareSettings: CloudflareSettings,
        projects: [AppProject],
        tunnelRoutes: [TunnelRoute],
        warnings: [String]
    ) {
        self.sourceDirectory = sourceDirectory
        self.cloudflareSettings = cloudflareSettings
        self.projects = projects
        self.tunnelRoutes = tunnelRoutes
        self.warnings = warnings
    }
}

public struct MindImportSummary {
    public var importedProjects: Int
    public var importedRoutes: Int
    public var warnings: [String]

    public init(importedProjects: Int, importedRoutes: Int, warnings: [String]) {
        self.importedProjects = importedProjects
        self.importedRoutes = importedRoutes
        self.warnings = warnings
    }

    public var message: String {
        var lines = [
            "Imported \(importedProjects) project(s).",
            "Imported \(importedRoutes) tunnel route(s)."
        ]

        if !warnings.isEmpty {
            lines.append("")
            lines.append("Warnings:")
            lines.append(contentsOf: warnings)
        }

        return lines.joined(separator: "\n")
    }
}

public struct CloudflaredConfigSnapshot: Equatable {
    public var tunnelName: String
    public var credentialsFilePath: String
    public var routes: [TunnelRoute]
    public var warnings: [String]
    // Also cover rules that have no representable TunnelRoute, such as SSH services.
    fileprivate var disabledHosts: Set<String> = []
    fileprivate var disableAllRoutes = false

    public init(tunnelName: String, credentialsFilePath: String, routes: [TunnelRoute], warnings: [String]) {
        self.tunnelName = tunnelName
        self.credentialsFilePath = credentialsFilePath
        self.routes = routes
        self.warnings = warnings
    }
}

public enum MindImportServiceError: LocalizedError {
    case directoryNotFound(String)
    case unreadableFile(String)
    case invalidFile(String)

    public var errorDescription: String? {
        switch self {
        case .directoryNotFound(let path):
            return "Mind directory not found at \(path)"
        case .unreadableFile(let path):
            return "Could not read \(path)."
        case .invalidFile(let path):
            return "Invalid data in \(path)."
        }
    }
}

private struct MindSitesFile: Decodable {
    struct Entry: Decodable {
        let route: TunnelRoute
        let restricted: Bool

        private enum CodingKeys: String, CodingKey { case path, originRequest }

        init(from decoder: Decoder) throws {
            route = NestValidation.normalizedTunnelRoute(try TunnelRoute(from: decoder))
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            restricted = fields.contains(.path) || fields.contains(.originRequest)
        }
    }

    var sites: [Entry]
}

private struct MindCloudflareFile: Decodable {
    var apiToken: String
    var zoneId: String
    var accountId: String
    var tunnelId: String
    var tunnelDomain: String
}

public enum MindImportService {
    public static func buildPayload(
        from directory: URL,
        existingSites: [Site],
        existingRoutes: [TunnelRoute] = [],
        currentSettings: AppSettings
    ) throws -> MindImportPayload {
        guard FileManager.default.fileExists(atPath: directory.path) else {
            throw MindImportServiceError.directoryNotFound(directory.path)
        }

        let dataDirectory = directory.appendingPathComponent("data")
        let projects = try load([AppProject].self, at: dataDirectory.appendingPathComponent("projects.json")) ?? []
        let mindRoutes = try load(MindSitesFile.self, at: dataDirectory.appendingPathComponent("sites.json"))?.sites ?? []
        let cloudflareFile = try load(MindCloudflareFile.self, at: dataDirectory.appendingPathComponent("cloudflare.json"))

        let liveConfigPath = currentSettings.cloudflareSettings.configPath.isEmpty
            ? CloudflareSettings.detectDefaults().configPath
            : currentSettings.cloudflareSettings.configPath
        let liveSnapshot = try loadLiveSnapshot(configPath: liveConfigPath)

        // Mind and the live config only fill gaps: values already set in Nest are kept, and an
        // empty token in Mind's file never clears the one in the Keychain.
        var settings = currentSettings.cloudflareSettings
        if let cloudflareFile {
            settings = settings.fillingEmptyFields(from: CloudflareSettings(
                apiToken: cloudflareFile.apiToken,
                zoneId: cloudflareFile.zoneId,
                accountId: cloudflareFile.accountId,
                tunnelId: cloudflareFile.tunnelId,
                tunnelDomain: cloudflareFile.tunnelDomain
            ))
        }
        settings = settings.fillingEmptyFields(from: CloudflareSettings(
            tunnelName: liveSnapshot.tunnelName,
            credentialsFilePath: liveSnapshot.credentialsFilePath
        ))
        if settings.configPath.isEmpty {
            settings.configPath = liveConfigPath
        }
        if settings.tunnelId.isEmpty, !settings.credentialsFilePath.isEmpty {
            settings.tunnelId = URL(fileURLWithPath: settings.credentialsFilePath).deletingPathExtension().lastPathComponent
        }
        if settings.tunnelDomain.isEmpty, !settings.tunnelId.isEmpty {
            settings.tunnelDomain = "\(settings.tunnelId).cfargotunnel.com"
        }

        var warnings = liveSnapshot.warnings
        var routeMap = Dictionary(liveSnapshot.routes.map { ($0.publicHostname, $0) }, uniquingKeysWith: { first, _ in first })
        // A live ingress entry is a snapshot, with no project ID or enabled flag.
        // Fill gaps only. Preserve Nest's links and explicit disabled state, while
        // keeping any unsupported live rule disabled even if it had no candidate.
        for var existing in existingRoutes.map(NestValidation.normalizedTunnelRoute) {
            let host = existing.publicHostname
            let live = routeMap.removeValue(forKey: host)
            if liveSnapshot.disabledHosts.contains(host) || live?.active == false {
                existing.active = false
                routeMap[host] = existing
            }
        }
        let groups = Dictionary(grouping: mindRoutes) { NestValidation.normalizedDomain($0.route.publicHostname) }
        for host in groups.keys.sorted() {
            guard let group = groups[host], let entry = group.first else { continue }
            var merged = entry.route
            if group.count > 1 {
                warnings.append("Several Mind routes share \(host). Nest left the hostname disabled.")
            } else if entry.restricted {
                warnings.append("Nest cannot preserve the path or origin options for \(host). This hostname was not enabled.")
            }
            // A Mind record must never reactivate a live rule whose restrictions
            // cannot be preserved by Nest's single route per hostname.
            let blocked = liveSnapshot.disableAllRoutes || liveSnapshot.disabledHosts.contains(host) || group.count > 1 || entry.restricted
            merged.active = !blocked && (merged.active || routeMap[host]?.active == true)

            if merged.kind == .php, merged.linkMode != .manual,
               let site = existingSites.first(where: {
                   $0.domain == merged.localDomain
                   || $0.domain == merged.linkedSiteDomain
                   || $0.domain == "\(merged.localDomain).test"
               }) {
                merged.linkedSiteDomain = site.domain
            }

            if merged.kind == .app, merged.linkMode != .manual, merged.linkedProjectID == nil,
               let project = projects.first(where: { $0.hostname == merged.localDomain || $0.hostname == merged.publicHostname }) {
                merged.linkedProjectID = project.id
            }

            routeMap[host] = merged
        }

        if liveSnapshot.routes.isEmpty, mindRoutes.isEmpty {
            warnings.append("No tunnel routes were found in Mind or the live cloudflared config.")
        }

        return MindImportPayload(
            sourceDirectory: directory,
            cloudflareSettings: settings,
            projects: projects.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending },
            tunnelRoutes: routeMap.values.sorted { $0.publicHostname.localizedCaseInsensitiveCompare($1.publicHostname) == .orderedAscending },
            warnings: warnings
        )
    }

    /// The supported block-style YAML subset mirrors the cloudflared format Nest writes.
    /// Keep a disabled candidate for inspection if the origin itself is representable.
    private struct LiveRule {
        var fields: [String: String] = [:]
        var unsupported = false

        var hostname: String { NestValidation.normalizedDomain(fields["hostname"] ?? "") }
        var isFallback: Bool { hostname.isEmpty && fields["service"] == "http_status:404" && !unsupported }

        mutating func add(key: String, value: String?) {
            switch key {
            case "originRequest":
                if value != nil { unsupported = true }
            case "hostname", "service", "httpHostHeader", "noTLSVerify":
                guard let value, fields[key] == nil else { unsupported = true; return }
                fields[key] = value
            default:
                // Includes path matchers and origin settings that Nest cannot round trip.
                unsupported = true
            }
        }

        var candidate: TunnelRoute? {
            guard let service = fields["service"], !hostname.isEmpty, !hostname.hasSuffix(".") else { return nil }
            // Without a Host override cloudflared forwards the original public hostname.
            var origin: [String: Any] = ["httpHostHeader": fields["httpHostHeader"] ?? hostname]
            if let value = fields["noTLSVerify"] {
                guard let flag = Bool(value.lowercased()) else { return nil }
                origin["noTLSVerify"] = flag
            }
            let raw: [String: Any] = ["hostname": hostname, "service": service, "originRequest": origin]
            guard let rule = try? TunnelSyncPlan.Rule(raw, defaults: [:]),
                  var route = rule.importCandidate else { return nil }
            route.id = TunnelRoute.defaultID(from: hostname)
            return route
        }
    }

    public static func parseConfigString(_ content: String, configPath: String) -> CloudflaredConfigSnapshot {
        var snapshot = CloudflaredConfigSnapshot(tunnelName: "", credentialsFilePath: "", routes: [], warnings: [])
        var rules: [LiveRule] = []
        var inIngress = false
        var itemIndent: Int?

        for raw in content.split(whereSeparator: \.isNewline) {
            var line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            let indent = raw.prefix(while: \.isWhitespace).count
            let item = line == "-" || line.hasPrefix("- ")
            if indent == 0 && !item { inIngress = false }
            if inIngress, item, itemIndent == nil || itemIndent == indent {
                itemIndent = indent
                rules.append(LiveRule())
                line = line.dropFirst().trimmingCharacters(in: .whitespaces)
                if line.isEmpty { continue }
            }
            guard let colon = line.firstIndex(of: ":") else {
                if inIngress { snapshot.disableAllRoutes = true }
                continue
            }
            let key = NestValidation.decodedYAMLScalar(String(line[..<colon])) ?? ""
            let rawValue = String(line[line.index(after: colon)...])
            let value = NestValidation.decodedYAMLScalar(rawValue)
            if inIngress {
                guard !rules.isEmpty else { snapshot.disableAllRoutes = true; continue }
                rules[rules.count - 1].add(key: key, value: value)
            } else if indent == 0 {
                switch key {
                case "tunnel": snapshot.tunnelName = value ?? ""
                case "credentials-file": snapshot.credentialsFilePath = value ?? ""
                case "ingress":
                    inIngress = true
                    if value != nil { snapshot.disableAllRoutes = true }
                case "originRequest":
                    // Global defaults can change every origin, including access checks.
                    snapshot.disableAllRoutes = true
                default: break
                }
            }
        }

        let groups = Dictionary(grouping: rules.filter { !$0.isFallback }, by: \.hostname)
        if groups[""] != nil { snapshot.disableAllRoutes = true }
        if snapshot.disableAllRoutes {
            snapshot.warnings.append("Nest left routes disabled because \(configPath) contains unsupported global options or ingress rules.")
        }
        for host in groups.keys.sorted() where !host.isEmpty {
            guard let group = groups[host], let first = group.first else { continue }
            var candidate = group.lazy.compactMap(\.candidate).first
            if group.count > 1 {
                snapshot.disabledHosts.insert(host)
                snapshot.warnings.append("\(host) appears in several cloudflared ingress rules. Nest left this hostname disabled.")
            } else if first.unsupported || candidate == nil {
                snapshot.disabledHosts.insert(host)
                snapshot.warnings.append("Nest cannot preserve the path, options or service for \(host). This hostname was not enabled.")
            }
            candidate?.active = !snapshot.disableAllRoutes && !snapshot.disabledHosts.contains(host)
            if let candidate { snapshot.routes.append(candidate) }
        }
        return snapshot
    }

    /// Missing files are optional. An existing file that failed to load must leave
    /// the one-time migration retryable instead of committing an incomplete import.
    private static func readOptionalFile(_ url: URL) throws -> Data? {
        do {
            return try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        } catch {
            throw MindImportServiceError.unreadableFile(url.path)
        }
    }

    private static func load<T: Decodable>(_ type: T.Type, at url: URL) throws -> T? {
        guard let data = try readOptionalFile(url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { input in
            let value = try input.singleValueContainer()
            if let text = try? value.decode(String.self), let date = StoreDateParser.date(from: text) { return date }
            return try Date(from: input)
        }
        do {
            return try decoder.decode(type, from: data)
        } catch {
            throw MindImportServiceError.invalidFile(url.path)
        }
    }

    private static func loadLiveSnapshot(configPath: String) throws -> CloudflaredConfigSnapshot {
        guard !configPath.isEmpty, let data = try readOptionalFile(URL(fileURLWithPath: configPath)) else {
            return CloudflaredConfigSnapshot(tunnelName: "", credentialsFilePath: "", routes: [], warnings: [])
        }
        guard let content = String(data: data, encoding: .utf8) else {
            throw MindImportServiceError.invalidFile(configPath)
        }
        return parseConfigString(content, configPath: configPath)
    }
}
