import CoreFoundation
import CryptoKit
import Foundation

/// A snapshot of the account, destination, planned ingress and current remote configuration.
/// The API token, credentials file, generated route IDs and timestamps never enter the digest.
public struct TunnelSyncPreview: Equatable, Sendable {
    public struct Change: Sendable {
        public enum Kind: String, Sendable {
            case add = "Add", update = "Change", remove = "Remove", reorder = "Reorder"
        }
        public let kind: Kind
        public let title: String
        public let detail: String
        public let importable: Bool

        init(_ kind: Kind, _ title: String, _ detail: String, importable: Bool = false) {
            self.kind = kind
            self.title = title
            self.detail = detail
            self.importable = importable
        }
    }

    public let tunnelName: String
    public let tunnelID: String
    public let confirmationID: String
    public let hasRemoteRoutes: Bool
    public let changes: [Change]
    public let importableRoutes: [TunnelRoute]
    /// Hostnames Cloudflare already routes to this tunnel, in any zone.
    public let remoteHostnames: Set<String>

    public var hasChanges: Bool { !changes.isEmpty }
    public var requiresConfirmation: Bool { changes.contains { $0.kind != .add } }

    public var summary: String {
        var lines = ["Cloudflare tunnel \(tunnelName) (\(tunnelID))"]
        if !hasChanges { lines.append("The remote rules already match Nest.") }
        for change in changes {
            lines.append("\(change.kind.rawValue) \(change.title). \(change.detail)" +
                (change.importable ? " Available to import." : ""))
        }
        lines.append("WARP settings and existing DNS records are preserved.")
        return lines.joined(separator: "\n")
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.confirmationID == rhs.confirmationID
    }
}

/// Construct this from the same GET used for the PUT. Retain all configuration outside
/// ingress, including WARP options and global origin defaults unknown to Nest.
struct TunnelSyncPlan {
    let preview: TunnelSyncPreview
    let payload: Data

    init(settings: CloudflareSettings, routes: [TunnelRoute], resolved: [ResolvedTunnelRoute],
         config: [String: Any]) throws {
        let remote: [[String: Any]]
        if let ingress = config["ingress"] {
            guard let objects = ingress as? [[String: Any]] else { throw CloudflareServiceError.invalidResponse }
            remote = objects
        } else {
            remote = []
        }

        let planned: [[String: Any]] = resolved.map { route -> [String: Any] in
            var origin: [String: Any] = ["httpHostHeader": route.httpHostHeader]
            if route.noTLSVerify { origin["noTLSVerify"] = true }
            return ["hostname": route.hostname, "service": route.service, "originRequest": origin]
        } + [["hostname": "", "service": "http_status:404", "originRequest": ["httpHostHeader": ""]]]

        var next = config
        next["ingress"] = planned
        if next["warp-routing"] == nil { next["warp-routing"] = ["enabled": false] }
        payload = try JSONSerialization.data(withJSONObject: ["config": next])

        let defaults = config["originRequest"] as? [String: Any] ?? [:]
        let original = try remote.map { try Rule($0, defaults: defaults) }
        let desired = try planned.map { try Rule($0, defaults: defaults) }
        let localHosts = Set(routes.map { NestValidation.normalizedDomain($0.publicHostname) })
        let old = Dictionary(grouping: original, by: \.host)
        let new = Dictionary(grouping: desired, by: \.host)
        guard new.values.allSatisfy({ $0.count == 1 }) else {
            throw CloudflareServiceError.invalidTunnelConfiguration(["Each active hostname must be unique."])
        }

        var changes: [TunnelSyncPreview.Change] = []
        var imports: [TunnelRoute] = []
        for (index, rule) in original.enumerated() {
            let repeated = old[rule.host]?.count != 1
            if !repeated, let replacement = new[rule.host]?.first {
                if rule != replacement {
                    changes.append(.init(.update, rule.title,
                        "Currently \(rule.description). Nest will use \(replacement.description).\(rule.optionWarning)"))
                }
            } else {
                // A wildcard or a path rule cannot become a whole hostname on import.
                // A disabled local route also reserves its hostname.
                let candidate = repeated || localHosts.contains(rule.host) ? nil : rule.importCandidate
                if let candidate { imports.append(candidate) }
                let reason: String
                if repeated { reason = " Rule \(index + 1) shares its hostname with another rule. Nest cannot import this group." }
                else if localHosts.contains(rule.host) { reason = " The local route is disabled." }
                else if candidate == nil { reason = " Nest cannot import this rule." }
                else { reason = "" }
                changes.append(.init(.remove, rule.title, rule.description + "." + reason + rule.optionWarning,
                                     importable: candidate != nil))
            }
        }
        for rule in desired where old[rule.host]?.count != 1 {
            changes.append(.init(.add, rule.title, rule.description + "."))
        }

        // Positions shift when other rules are added or removed. Compare relative order
        // only among rules carried over, including the final fallback.
        let before = original.filter { old[$0.host]?.count == 1 && new[$0.host] != nil }
        let after = desired.filter { old[$0.host]?.count == 1 }
        if before.map(\.host) != after.map(\.host) {
            changes.append(.init(.reorder, "matching rules",
                "Current order is \(before.map(\.title).joined(separator: ", ")). Nest will use \(after.map(\.title).joined(separator: ", "))."))
        }

        let snapshot: [String: Any] = [
            "account": settings.accountId, "zone": settings.zoneId, "tunnel": settings.tunnelId,
            "domain": settings.tunnelDomain, "remote": config, "planned": planned
        ]
        let data = try JSONSerialization.data(withJSONObject: snapshot, options: [.sortedKeys])
        let digest = SHA256.hash(data: data).prefix(16).map { String(format: "%02x", $0) }.joined()
        preview = TunnelSyncPreview(tunnelName: settings.tunnelName, tunnelID: settings.tunnelId,
            confirmationID: digest, hasRemoteRoutes: !original.isEmpty && original != [desired.last!],
            changes: changes, importableRoutes: imports, remoteHostnames: Set(original.map(\.host)))
    }

    /// Match equivalent defaults, including an omitted catchall hostname. A remote
    /// override of a global option must still be flagged if publication would drop it.
    struct Rule: Equatable {
        let host: String
        let service: String
        let header: String
        let skipTLS: Bool
        let options: [String]

        init(_ object: [String: Any], defaults: [String: Any]) throws {
            func string(_ value: Any?) throws -> String {
                if value == nil || value is NSNull { return "" }
                guard let string = value as? String else { throw CloudflareServiceError.invalidResponse }
                return string
            }
            host = NestValidation.normalizedDomain(try string(object["hostname"]))
            service = try string(object["service"])
            guard !service.isEmpty else { throw CloudflareServiceError.invalidResponse }
            var origin: [String: Any] = [:]
            if let raw = object["originRequest"], !(raw is NSNull) {
                guard let parsed = raw as? [String: Any] else { throw CloudflareServiceError.invalidResponse }
                origin = parsed
            }
            header = try string(origin["httpHostHeader"] ?? defaults["httpHostHeader"])
            if let raw = origin["noTLSVerify"] ?? defaults["noTLSVerify"], !(raw is NSNull) {
                guard let value = raw as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else {
                    throw CloudflareServiceError.invalidResponse
                }
                skipTLS = value.boolValue
            } else {
                skipTLS = false
            }
            var extra = object.keys.filter { !["hostname", "service", "path", "originRequest"].contains($0) }
            if !(try string(object["path"])).isEmpty { extra.append("path") }
            if defaults["noTLSVerify"] as? Bool == true, !skipTLS {
                extra.append("noTLSVerify")
            }
            extra += origin.keys.filter { !["httpHostHeader", "noTLSVerify"].contains($0) }
            options = extra.sorted()
        }

        var title: String {
            if host.isEmpty { return options.contains("path") ? "Path rule" : "Default rule" }
            return host
        }

        var description: String {
            // A custom service URL can contain credentials. Show only its origin.
            var destination = "custom service"
            let statusPrefix = "http_status:"
            if service.hasPrefix(statusPrefix), let code = Int(service.dropFirst(statusPrefix.count)) {
                destination = "HTTP \(code)"
            } else if let url = URLComponents(string: service), let scheme = url.scheme, let host = url.host {
                destination = "\(scheme)://\(host)" + (url.port.map { ":\($0)" } ?? "")
                if !url.path.isEmpty || url.query != nil || url.user != nil || url.password != nil || url.fragment != nil {
                    destination += " (additional URL details hidden)"
                }
            }
            var parts = [destination]
            if !header.isEmpty { parts.append("Host \(header)") }
            if skipTLS { parts.append("TLS verification disabled") }
            return parts.joined(separator: ", ")
        }

        var optionWarning: String {
            options.isEmpty ? "" : " Nest cannot preserve \(options.joined(separator: ", "))."
        }

        var importCandidate: TunnelRoute? {
            guard options.isEmpty, let dot = host.firstIndex(of: "."), !header.isEmpty,
                  NestValidation.normalizedDomain(header) == header else { return nil }
            let prefix = skipTLS ? "https://localhost:" : "http://localhost:"
            guard service.hasPrefix(prefix), let port = Int(service.dropFirst(prefix.count)),
                  service == prefix + String(port) else { return nil }
            let route = TunnelRoute(kind: skipTLS ? .php : .app, subdomain: String(host[..<dot]),
                publicDomain: String(host[host.index(after: dot)...]), localDomain: header,
                originPort: port, linkMode: .manual)
            return NestValidation.tunnelRouteIssues(route).isEmpty ? route : nil
        }
    }
}
