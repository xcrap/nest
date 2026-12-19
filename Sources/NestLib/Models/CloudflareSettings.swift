import Foundation

public struct CloudflareSettings: Codable, Equatable, Sendable {
    public var apiToken: String
    public var zoneId: String
    public var accountId: String
    public var tunnelId: String
    public var tunnelName: String
    public var tunnelDomain: String
    public var configPath: String
    public var credentialsFilePath: String

    public init(
        apiToken: String = "",
        zoneId: String = "",
        accountId: String = "",
        tunnelId: String = "",
        tunnelName: String = "",
        tunnelDomain: String = "",
        configPath: String = "",
        credentialsFilePath: String = ""
    ) {
        self.apiToken = apiToken
        self.zoneId = zoneId
        self.accountId = accountId
        self.tunnelId = tunnelId
        self.tunnelName = tunnelName
        self.tunnelDomain = tunnelDomain
        self.configPath = configPath
        self.credentialsFilePath = credentialsFilePath
    }

    enum CodingKeys: String, CodingKey { case apiToken, zoneId, accountId, tunnelId, tunnelName, tunnelDomain, configPath, credentialsFilePath }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        apiToken = try values.decodeIfPresent(String.self, forKey: .apiToken) ?? "" // Legacy import only.
        zoneId = try values.decodeIfPresent(String.self, forKey: .zoneId) ?? ""
        accountId = try values.decodeIfPresent(String.self, forKey: .accountId) ?? ""
        tunnelId = try values.decodeIfPresent(String.self, forKey: .tunnelId) ?? ""
        tunnelName = try values.decodeIfPresent(String.self, forKey: .tunnelName) ?? ""
        tunnelDomain = try values.decodeIfPresent(String.self, forKey: .tunnelDomain) ?? ""
        configPath = try values.decodeIfPresent(String.self, forKey: .configPath) ?? ""
        credentialsFilePath = try values.decodeIfPresent(String.self, forKey: .credentialsFilePath) ?? ""
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(zoneId, forKey: .zoneId)
        try values.encode(accountId, forKey: .accountId)
        try values.encode(tunnelId, forKey: .tunnelId)
        try values.encode(tunnelName, forKey: .tunnelName)
        try values.encode(tunnelDomain, forKey: .tunnelDomain)
        try values.encode(configPath, forKey: .configPath)
        try values.encode(credentialsFilePath, forKey: .credentialsFilePath)
    }

    public static func detectDefaults(homeDirectory: String = NSHomeDirectory()) -> CloudflareSettings {
        let configDirectory = (homeDirectory as NSString).appendingPathComponent(".cloudflared")
        let yamlPath = (configDirectory as NSString).appendingPathComponent("config.yaml")
        let ymlPath = (configDirectory as NSString).appendingPathComponent("config.yml")
        let configPath = FileManager.default.fileExists(atPath: yamlPath) ? yamlPath : ymlPath

        var settings = CloudflareSettings(
            configPath: configPath.isEmpty ? yamlPath : configPath
        )

        if FileManager.default.fileExists(atPath: settings.configPath) {
            // A broken configuration must not switch Auto Detect to a different
            // tunnel just because a credentials JSON file is also present.
            guard let content = try? String(contentsOfFile: settings.configPath, encoding: .utf8) else { return .init() }
            if let raw = rawValue(in: content, for: "tunnel") {
                guard let tunnelName = NestValidation.decodedYAMLScalar(raw), !tunnelName.isEmpty else { return .init() }
                settings.tunnelName = tunnelName
            }
            if let raw = rawValue(in: content, for: "credentials-file") {
                guard let credentials = NestValidation.decodedYAMLScalar(raw), !credentials.isEmpty else { return .init() }
                settings.credentialsFilePath = credentials
                settings.tunnelId = URL(fileURLWithPath: credentials).deletingPathExtension().lastPathComponent
            }
        }

        if settings.credentialsFilePath.isEmpty,
           let files = try? FileManager.default.contentsOfDirectory(atPath: configDirectory).filter({ $0.hasSuffix(".json") }),
           files.count == 1, let file = files.first {
            let jsonPath = (configDirectory as NSString).appendingPathComponent(file)
            settings.credentialsFilePath = jsonPath
            settings.tunnelId = URL(fileURLWithPath: jsonPath).deletingPathExtension().lastPathComponent
        }

        if settings.tunnelDomain.isEmpty, !settings.tunnelId.isEmpty {
            settings.tunnelDomain = "\(settings.tunnelId).cfargotunnel.com"
        }

        return settings
    }

    /// Applies auto-detected local tunnel values on top of these settings. Detection never
    /// knows the API token, zone or account, so those are always kept.
    public func mergingDetected(_ detected: CloudflareSettings) -> CloudflareSettings {
        var merged = self
        if !detected.tunnelName.isEmpty { merged.tunnelName = detected.tunnelName }
        if !detected.tunnelId.isEmpty { merged.tunnelId = detected.tunnelId }
        if !detected.tunnelDomain.isEmpty { merged.tunnelDomain = detected.tunnelDomain }
        if !detected.credentialsFilePath.isEmpty { merged.credentialsFilePath = detected.credentialsFilePath }
        // detectDefaults always proposes ~/.cloudflared/config.yml; only take it if it exists.
        if !detected.configPath.isEmpty, FileManager.default.fileExists(atPath: detected.configPath) || configPath.isEmpty {
            merged.configPath = detected.configPath
        }
        return merged
    }

    /// Takes each value from `other` only where this one is empty, so configured values win
    /// and an empty token never replaces a stored one.
    public func fillingEmptyFields(from other: CloudflareSettings) -> CloudflareSettings {
        var merged = self
        func fill(_ field: WritableKeyPath<CloudflareSettings, String>) {
            if merged[keyPath: field].isEmpty { merged[keyPath: field] = other[keyPath: field] }
        }
        fill(\.apiToken)
        fill(\.zoneId)
        fill(\.accountId)
        fill(\.tunnelId)
        fill(\.tunnelName)
        fill(\.tunnelDomain)
        fill(\.configPath)
        fill(\.credentialsFilePath)
        return merged
    }

    /// The keys an export always contains (the token is never exported).
    public static let nonSecretKeyNames = [
        CodingKeys.tunnelName, .tunnelId, .tunnelDomain, .configPath, .credentialsFilePath, .zoneId, .accountId
    ].map(\.rawValue)

    /// Whether any exported (non-secret) field is set; an unrelated JSON file decodes with none.
    public var hasNonSecretValues: Bool {
        [tunnelName, tunnelId, tunnelDomain, configPath, credentialsFilePath, zoneId, accountId]
            .contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    public var hasLocalConfiguration: Bool {
        !tunnelName.isEmpty && !configPath.isEmpty && !credentialsFilePath.isEmpty
    }

    public var hasAPIConfiguration: Bool {
        !apiToken.isEmpty && !zoneId.isEmpty && !accountId.isEmpty && !tunnelId.isEmpty && !tunnelDomain.isEmpty
    }

    private static func rawValue(in content: String, for key: String) -> String? {
        let prefix = "\(key):"
        for line in content.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix(prefix) else { continue }
            return String(trimmed.dropFirst(prefix.count))
        }
        return nil
    }
}
