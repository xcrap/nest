import Foundation

public enum NestValidation {
    public static func normalizedName(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func normalizedDomain(_ value: String, defaultTLD: String? = nil) -> String {
        var domain = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if domain.hasSuffix(".") {
            domain.removeLast()
        }

        if let defaultTLD, !defaultTLD.isEmpty, !domain.isEmpty, !domain.hasSuffix(".\(defaultTLD)") {
            domain += ".\(defaultTLD)"
        }

        return domain
    }

    /// A project's optional `.test` domain: `.test` is appended when missing, and a blank value means none.
    public static func normalizedLocalDomain(_ value: String?) -> String? {
        let domain = normalizedDomain(value ?? "", defaultTLD: "test")
        return domain.isEmpty ? nil : domain
    }

    static func normalizedTunnelRoute(_ route: TunnelRoute) -> TunnelRoute {
        var updated = route
        updated.subdomain = normalizedName(route.subdomain).lowercased()
        updated.publicDomain = normalizedDomain(route.publicDomain)
        updated.localDomain = normalizedDomain(route.localDomain)
        let linkedSiteDomain = route.linkedSiteDomain.map { normalizedDomain($0, defaultTLD: "test") }
        updated.linkedSiteDomain = linkedSiteDomain?.isEmpty == true ? nil : linkedSiteDomain
        return updated
    }

    /// The editable label for a `.test` site domain: only the trailing TLD is removed.
    public static func siteDomainLabel(_ domain: String) -> String {
        domain.hasSuffix(".test") ? String(domain.dropLast(".test".count)) : domain
    }

    /// Caddy, launchd and cloudflared read `~` as a folder name, so a typed one is expanded first.
    public static func expandedPath(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("~") ? (trimmed as NSString).expandingTildeInPath : trimmed
    }

    public static func normalizedRelativePath(_ value: String, fallback: String = ".") -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? fallback : trimmed
    }

    public static func siteIssues(_ site: Site) -> [String] {
        var issues: [String] = []

        if normalizedName(site.name).isEmpty {
            issues.append("Site name is required.")
        }

        issues.append(contentsOf: domainIssues(site.domain, field: "Site domain", requiredTLD: "test"))
        issues.append(contentsOf: absolutePathIssues(site.rootPath, field: "Site root path"))
        issues.append(contentsOf: relativePathIssues(site.documentRoot, field: "Document root"))
        issues.append(contentsOf: pathIssues(site.resolvedDocumentRoot, field: "Resolved document root"))
        issues.append(contentsOf: caddyPathIssues(site.resolvedDocumentRoot, field: "Site path"))

        return issues
    }

    /// Caddy expands `{…}` placeholders and has no backslash escape inside quoted tokens,
    /// so paths containing these characters would silently point somewhere else.
    public static func caddyPathIssues(_ value: String, field: String) -> [String] {
        value.contains(where: { "{}\\".contains($0) })
            ? ["\(field) cannot contain {, } or \\ characters."]
            : []
    }

    public static func projectIssues(_ project: AppProject) -> [String] {
        var issues: [String] = []

        if normalizedName(project.name).isEmpty {
            issues.append("Project name is required.")
        }

        issues.append(contentsOf: domainIssues(project.hostname, field: "Project hostname"))
        issues.append(contentsOf: absolutePathIssues(project.directory, field: "Project directory"))
        issues.append(contentsOf: portIssues(project.port, field: "Project port"))
        issues.append(contentsOf: localDomainIssues(project))

        if let issue = commandPortIssue(project) { issues.append(issue) }

        if containsControlCharacters(project.command) {
            issues.append("Project command cannot contain control characters.")
        }

        return issues
    }

    static func commandPortIssue(_ project: AppProject) -> String? {
        guard let value = ProjectCommandResolver.explicitPort(in: project.command), Int(value) != project.port else { return nil }
        return "The command sets a different PORT. Remove the assignment or set it to \(project.port)."
    }

    /// A project's local domain becomes a Caddy site address, so it must be a `.test` domain
    /// made of plain DNS labels. Empty when the project has none.
    public static func localDomainIssues(_ project: AppProject) -> [String] {
        guard let localDomain = project.localDomain else { return [] }
        return domainIssues(localDomain, field: "Local domain", requiredTLD: "test")
    }

    /// Caddy refuses a config that defines one address twice, so a project's local domain may
    /// not be any site's domain (a stopped site can be switched on later) or another project's.
    /// `otherProjects` must not include `project` itself.
    public static func localDomainConflicts(_ project: AppProject, sites: [Site], otherProjects: [AppProject]) -> [String] {
        guard let localDomain = project.localDomain else { return [] }
        if let site = sites.first(where: { $0.domain == localDomain }) {
            return ["The site '\(site.name)' already uses \(localDomain)."]
        }
        if let other = otherProjects.first(where: { $0.localDomain == localDomain }) {
            return ["The project '\(other.name)' already uses \(localDomain)."]
        }
        return []
    }

    public static func tunnelRouteIssues(_ route: TunnelRoute) -> [String] {
        var issues: [String] = []

        if !isValidDNSLabel(route.subdomain) {
            issues.append("Tunnel subdomain must be a valid DNS label.")
        }

        issues.append(contentsOf: domainIssues(route.publicDomain, field: "Public domain"))
        issues.append(contentsOf: domainIssues(route.publicHostname, field: "Public hostname"))

        if !route.localDomain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            issues.append(contentsOf: domainIssues(route.localDomain, field: "Local hostname"))
        }

        issues.append(contentsOf: portIssues(route.originPort, field: route.kind == .php ? "HTTPS port" : "Port"))

        return issues
    }

    public static func cloudflareSettingsIssues(_ settings: CloudflareSettings) -> [String] {
        var issues: [String] = []

        if settings.tunnelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            issues.append("Cloudflare tunnel name is required.")
        }

        if !settings.tunnelDomain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            issues.append(contentsOf: domainIssues(settings.tunnelDomain, field: "Cloudflare tunnel domain"))
            if let mismatch = tunnelDomainMismatch(settings) { issues.append(mismatch) }
        }

        issues.append(contentsOf: pathIssues(settings.configPath, field: "cloudflared config path"))
        issues.append(contentsOf: pathIssues(settings.credentialsFilePath, field: "cloudflared credentials path"))

        return issues
    }

    /// Standard Cloudflare DNS targets encode the tunnel UUID. Preserve custom
    /// hostnames, which need not encode any ID.
    static func tunnelDomainMismatch(_ settings: CloudflareSettings) -> String? {
        let suffix = ".cfargotunnel.com"
        let domain = normalizedDomain(settings.tunnelDomain)
        let selected = normalizedName(settings.tunnelId).lowercased()
        guard !selected.isEmpty, domain.hasSuffix(suffix) else { return nil }
        let target = String(domain.dropLast(suffix.count))
        guard CloudflareService.isValidTunnelIdentifier(target),
              target.replacingOccurrences(of: "-", with: "") != selected.replacingOccurrences(of: "-", with: "")
        else { return nil }
        return "The Cloudflare tunnel domain points to a different tunnel. Set the tunnel domain and Tunnel ID to the same UUID."
    }

    public static func normalizedCloudflareSettings(_ settings: CloudflareSettings) -> CloudflareSettings {
        var updated = settings
        updated.apiToken = settings.apiToken.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.zoneId = settings.zoneId.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.accountId = settings.accountId.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.tunnelId = settings.tunnelId.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.tunnelName = settings.tunnelName.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.tunnelDomain = normalizedDomain(settings.tunnelDomain)
        updated.configPath = expandedPath(settings.configPath)
        updated.credentialsFilePath = expandedPath(settings.credentialsFilePath)
        return updated
    }

    public static func domainIssues(_ value: String, field: String, requiredTLD: String? = nil) -> [String] {
        let domain = normalizedDomain(value)
        if domain.isEmpty {
            return ["\(field) is required."]
        }

        if containsControlCharacters(domain) {
            return ["\(field) cannot contain control characters."]
        }

        let labels = domain.split(separator: ".", omittingEmptySubsequences: false)
        if labels.count < 2 || labels.contains(where: { $0.isEmpty }) {
            return ["\(field) must be a fully-qualified domain name."]
        }

        if let requiredTLD, labels.last.map(String.init) != requiredTLD {
            return ["\(field) must end in .\(requiredTLD)."]
        }

        for label in labels where !isValidDNSLabel(String(label)) {
            return ["\(field) contains an invalid DNS label."]
        }

        return []
    }

    public static func absolutePathIssues(_ value: String, field: String) -> [String] {
        var issues = pathIssues(value, field: field)
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        // `isAbsolutePath` also accepts `~`.
        if !trimmed.isEmpty, !trimmed.hasPrefix("/") {
            issues.append("\(field) must be an absolute path.")
        }
        return issues
    }

    public static func pathIssues(_ value: String, field: String) -> [String] {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return ["\(field) is required."]
        }

        if value.contains("\0") || containsControlCharacters(value) {
            return ["\(field) cannot contain control characters."]
        }

        return []
    }

    public static func relativePathIssues(_ value: String, field: String) -> [String] {
        let trimmed = normalizedRelativePath(value)
        if trimmed.isEmpty {
            return ["\(field) is required."]
        }

        if trimmed == "." {
            return []
        }

        if trimmed.hasPrefix("/") {
            return ["\(field) must be relative to the site root."]
        }

        if trimmed.contains("\\") || containsControlCharacters(trimmed) {
            return ["\(field) contains invalid characters."]
        }

        let components = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        if components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) {
            return ["\(field) must stay inside the site root."]
        }

        return []
    }

    public static func portIssues(_ value: Int, field: String) -> [String] {
        (1...65_535).contains(value) ? [] : ["\(field) must be between 1 and 65535."]
    }

    public static func isValidDNSLabel(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.count <= 63 else { return false }
        guard value.first != "-", value.last != "-" else { return false }

        return value.unicodeScalars.allSatisfy { scalar in
            (48...57).contains(scalar.value)
                || (65...90).contains(scalar.value)
                || (97...122).contains(scalar.value)
                || scalar == "-"
        }
    }

    /// Caddy only recognizes `\"` inside a quoted token; any other backslash is kept literally.
    /// Values reaching here are validated with `caddyPathIssues`, so only quotes need escaping.
    public static func caddyfileArgument(_ value: String) -> String {
        "\"\(value.replacingOccurrences(of: "\"", with: "\\\""))\""
    }

    public static func yamlScalar(_ value: String) -> String {
        if isPlainYAMLScalar(value) {
            return value
        }
        return "\"\(escapedString(value))\""
    }

    /// Decode the single-line scalars used in cloudflared files. Nest's own
    /// double-quoted output uses JSON escapes. YAML single quotes use doubled apostrophes.
    static func decodedYAMLScalar(_ raw: String) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = text.first, first != "#" else { return nil }
        if first == "\"" || first == "'" {
            // A comment may follow the closing quote. A # inside the quotes is literal.
            let quoted = #"^(?:"(?:[^"\\]|\\.)*"|'(?:[^']|'')*')(?=$|[ \t]+#)"#
            guard let range = text.range(of: quoted, options: .regularExpression) else { return nil }
            let scalar = text[range]
            if first == "\"" {
                return try? JSONDecoder().decode(String.self, from: Data(scalar.utf8))
            }
            return scalar.dropFirst().dropLast().replacingOccurrences(of: "''", with: "'")
        }
        if let comment = text.range(of: #"[ \t]+#"#, options: .regularExpression) {
            return String(text[..<comment.lowerBound])
        }
        return text
    }

    public static func containsControlCharacters(_ value: String) -> Bool {
        value.unicodeScalars.contains { scalar in
            scalar.value < 32 || scalar.value == 127
        }
    }

    private static let yamlReservedWords: Set<String> = [
        "y", "n", "yes", "no", "true", "false", "on", "off", "null", "~"
    ]

    /// Plain scalars must stay strings: no leading indicator, trailing colon, keyword or number.
    private static func isPlainYAMLScalar(_ value: String) -> Bool {
        guard let first = value.unicodeScalars.first, let last = value.unicodeScalars.last else { return false }
        let safeCharacters = value.unicodeScalars.allSatisfy { scalar in
            (48...57).contains(scalar.value)
                || (65...90).contains(scalar.value)
                || (97...122).contains(scalar.value)
                || "-._~:/@".unicodeScalars.contains(scalar)
        }
        guard safeCharacters else { return false }
        guard !"-:~@.".unicodeScalars.contains(first), last != ":" else { return false }
        guard !yamlReservedWords.contains(value.lowercased()) else { return false }
        return Double(value) == nil && Int(value) == nil
    }

    private static func escapedString(_ value: String) -> String {
        var escaped = ""
        escaped.reserveCapacity(value.count)

        for scalar in value.unicodeScalars {
            switch scalar {
            case "\\":
                escaped += "\\\\"
            case "\"":
                escaped += "\\\""
            case "\n":
                escaped += "\\n"
            case "\r":
                escaped += "\\r"
            case "\t":
                escaped += "\\t"
            default:
                escaped.unicodeScalars.append(scalar)
            }
        }

        return escaped
    }
}
