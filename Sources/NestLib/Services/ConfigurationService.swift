import CryptoKit
import Foundation

public struct ConfigurationFailure: LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// A cloudflared config that Nest didn't write and that holds things Nest would drop. Values are
/// never included, because the file can contain credentials.
public struct ExistingTunnelConfiguration: LocalizedError, Equatable, Sendable {
    public let path: String
    /// Hostnames the file serves that no enabled Nest route covers.
    public let hostnames: [String]
    /// Names of other settings in the file, such as `warp-routing`.
    public let otherSettings: [String]
    public let usesAnotherTunnel: Bool
    /// Identifies the exact content the user is asked about.
    let digest: String

    init?(text: String, path: String, settings: CloudflareSettings, servedHostnames: [String]) {
        func value(_ raw: Substring) -> String {
            var text = raw.trimmingCharacters(in: .whitespaces)
            if let quote = text.first, quote == "\"" || quote == "'" {
                text = String(text.dropFirst().prefix { $0 != quote })
            } else if let comment = text.range(of: #"\s#"#, options: .regularExpression) {
                text = text[..<comment.lowerBound].trimmingCharacters(in: .whitespaces)
            }
            return text
        }
        var hostnames: [String] = [], other: [String] = [], anotherTunnel = false
        let served = Set(servedHostnames.map { $0.lowercased() })
        let ownTunnel = [settings.tunnelName, settings.tunnelId]
        func addInlineRules() { if !other.contains("inline rules") { other.append("inline rules") } }
        for line in text.split(whereSeparator: \.isNewline) {
            let body = line.drop { $0.isWhitespace || $0 == "-" }
            // Rules such as `- {hostname: …}` aren't read any further; asking is enough.
            if body.first == "{" || body.first == "[" { addInlineRules(); continue }
            guard !body.hasPrefix("#"), let colon = body.firstIndex(of: ":") else { continue }
            let key = String(body[..<colon]), content = value(body[body.index(after: colon)...])
            if line.first?.isWhitespace == false, line.first != "-" {
                if key == "ingress", !content.isEmpty { addInlineRules() }
                if key == "tunnel" { anotherTunnel = !content.isEmpty && !ownTunnel.contains(content) }
                else if !["credentials-file", "protocol", "ingress"].contains(key), !other.contains(key) { other.append(key) }
            } else if key == "hostname" {
                if !served.contains(content.lowercased()), !hostnames.contains(content) { hostnames.append(content) }
            } else if key == "path" {
                if !other.contains("path rules") { other.append("path rules") }
            } else if key == "service", line.drop(while: \.isWhitespace).first == "-", content != "http_status:404" {
                if !other.contains("a catch-all rule") { other.append("a catch-all rule") }
            }
        }
        guard !hostnames.isEmpty || !other.isEmpty || anotherTunnel else { return nil }
        self.path = path
        self.hostnames = hostnames
        self.otherSettings = other
        self.usesAnotherTunnel = anotherTunnel
        self.digest = ConfigurationService.digest(Data(text.utf8))
    }

    public var summary: String {
        var lines = ["Nest didn't write \(path)."]
        if usesAnotherTunnel { lines.append("It runs a different tunnel from the one in Settings.") }
        if !hostnames.isEmpty { lines.append("These hostnames would stop working: \(hostnames.joined(separator: ", ")).") }
        if !otherSettings.isEmpty { lines.append("These settings would be removed: \(otherSettings.joined(separator: ", ")).") }
        return lines.joined(separator: " ")
    }

    public var errorDescription: String? {
        summary + " Nothing was changed. Add those hostnames as routes in Nest, or choose another config path in Settings → Cloudflare."
    }
}

public enum ApplyState: Equatable {
    case unverified, pending, applying, applied(String), failed(String)
    public var label: String {
        switch self {
        case .unverified: return "Configuration not yet verified"
        case .pending: return "Pending changes"
        case .applying: return "Applying…"
        case .applied(let message): return message
        case .failed(let message): return "Failed: \(message)"
        }
    }
    public var isBusy: Bool { if case .applying = self { return true }; return false }
}

/// Serializes writes from the editor and generated configuration workflows.
/// Command/network boundaries are injectable so failures can be tested without live services.
public actor ConfigurationService {
    public static let shared = ConfigurationService()
    public typealias Command = (String, [String]) async -> CommandResult
    public typealias Reload = (String) async throws -> Void
    private let command: Command
    private let reload: Reload

    /// Caddy/editor files and the cloudflared config are independent, so a slow connector
    /// restart never holds up a site toggle.
    private enum Lane { case files, tunnel }
    private var locked: Set<Lane> = []
    private var waiters: [Lane: [CheckedContinuation<Void, Never>]] = [:]
    private func acquire(_ lane: Lane) async {
        if !locked.contains(lane) { locked.insert(lane); return }
        await withCheckedContinuation { waiters[lane, default: []].append($0) }
    }
    private func release(_ lane: Lane) {
        if waiters[lane]?.isEmpty ?? true { locked.remove(lane) }
        else { waiters[lane]!.removeFirst().resume() }
    }

    public init(command: @escaping Command = { await SystemProcess.captureAsync($0, arguments: $1) },
                reload: @escaping Reload = ConfigurationService.reloadCaddy) {
        self.command = command
        self.reload = reload
    }

    public static func reloadCaddy(_ content: String) async throws {
        var request = URLRequest(url: URL(string: "http://localhost:2019/load")!)
        request.timeoutInterval = 15
        request.httpMethod = "POST"
        request.setValue("text/caddyfile", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(content.utf8)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw ConfigurationFailure("Caddy rejected the reload: \(String(decoding: data, as: UTF8.self))")
        }
    }

    public nonisolated static func backupPath(for path: String) -> String {
        let file = URL(fileURLWithPath: path)
        let parent = file.deletingLastPathComponent()
        return parent.deletingLastPathComponent().appendingPathComponent(".nest-backups")
            .appendingPathComponent(parent.lastPathComponent + "-" + file.lastPathComponent + ".previous").path
    }

    /// The oldest version Nest has seen. Written once and never replaced, so the user's own file
    /// survives any number of later changes.
    public nonisolated static func firstBackupPath(for path: String) -> String {
        (backupPath(for: path) as NSString).deletingPathExtension + ".first"
    }

    private nonisolated static func backUp(_ content: Data, path: String) throws {
        let previous = backupPath(for: path)
        let first = firstBackupPath(for: path)
        if !FileManager.default.fileExists(atPath: first) {
            // Versions of Nest without a first backup may have left an older copy than the current file.
            let oldest = (try? Data(contentsOf: URL(fileURLWithPath: previous))) ?? content
            try writeBackup(oldest, to: first)
        }
        try writeBackup(content, to: previous)
    }

    /// Backups can hold passwords from the original files, so only this account may read them.
    private nonisolated static func writeBackup(_ content: Data, to path: String) throws {
        let fm = FileManager.default
        let file = URL(fileURLWithPath: path)
        let directory = file.deletingLastPathComponent()
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // Also closes folders and files left readable by earlier versions.
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        try content.write(to: file, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
    }

    public nonisolated static func digest(_ content: Data) -> String {
        SHA256.hash(data: content).map { String(format: "%02x", $0) }.joined()
    }

    /// Holds a digest of the last content Nest generated for a file, to tell its output from the user's.
    nonisolated static func writtenMarkerPath(for path: String) -> String {
        (backupPath(for: path) as NSString).deletingPathExtension + ".written"
    }

    private nonisolated static func recordWritten(_ content: String, path: String) {
        // Without a marker the next apply only keeps an extra copy or asks again.
        try? writeBackup(Data(digest(Data(content.utf8)).utf8), to: writtenMarkerPath(for: path))
    }

    private nonisolated static func writtenDigest(for path: String) -> String? {
        try? String(contentsOfFile: writtenMarkerPath(for: path), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Where a hand-edited copy of a generated file is kept. Named by content, so retrying an
    /// apply doesn't pile up copies.
    public nonisolated static func editedCopyPath(for path: String, content: Data) -> String {
        (backupPath(for: path) as NSString).deletingPathExtension + ".edited-" + digest(content).prefix(8)
    }

    /// Keeps a copy of a generated file that no longer matches what Nest last wrote.
    /// Returns its path only when the change is known to be the user's.
    private nonisolated static func keepEditedCopy(of path: String, replacedBy content: String) throws -> String? {
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        let current = try Data(contentsOf: URL(fileURLWithPath: path))
        guard current != Data(content.utf8) else { return nil }
        let written = writtenDigest(for: path)
        guard written != digest(current) else { return nil }
        // A file seen for the first time is about to become the first backup. If only a previous
        // version exists, from an earlier Nest, that one becomes the first backup instead.
        guard [firstBackupPath(for: path), backupPath(for: path)].contains(where: FileManager.default.fileExists) else { return nil }
        let copy = editedCopyPath(for: path, content: current)
        if !FileManager.default.fileExists(atPath: copy) { try writeBackup(current, to: copy) }
        // Earlier versions left no marker, so their own output lands here too. Keep it without comment.
        return written == nil ? nil : copy
    }

    /// The editor's last observed bytes, checked again after staged validation.
    public enum Baseline: Equatable, Sendable {
        case missing, existing(Data)

        public init(_ text: String?) {
            self = text.map { .existing(Data($0.utf8)) } ?? .missing
        }
    }

    public func save(content: String, path: String, baseline: Baseline? = nil, apply: Reload? = nil) async throws {
        await acquire(.files)
        defer { release(.files) }
        try await commit(content: content, path: path, baseline: baseline, apply: apply)
    }

    private func commit(content: String, path: String, baseline: Baseline? = nil, apply: Reload? = nil) async throws {
        let url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let old = FileManager.default.fileExists(atPath: path) ? try Data(contentsOf: url) : nil
        if let baseline, baseline != (old.map(Baseline.existing) ?? .missing) {
            throw ConfigurationFailure("This file changed while saving. Copy your draft before choosing Discard & Reload.")
        }
        let new = Data(content.utf8)
        // Saving unchanged content rewrites nothing, so the backup keeps the real previous
        // version for "Restore Previous Version". The apply still runs (e.g. a re-apply).
        let changed = old != new
        let previousPath = Self.backupPath(for: path)
        let earlierBackup = try? Data(contentsOf: URL(fileURLWithPath: previousPath))
        if changed {
            if let old { try Self.backUp(old, path: path) }
            try LinkedFile.write(new, to: path)
        }
        do {
            try await apply?(content)
        } catch {
            guard changed else { throw error }
            do {
                guard try Data(contentsOf: url) == new else {
                    throw ConfigurationFailure("A newer external edit was left in place.")
                }
                if let old { try LinkedFile.write(old, to: path) }
                else { try LinkedFile.remove(path) }
                // The live file is the old version again, so its backup must be the one before that.
                if let earlierBackup { try Self.writeBackup(earlierBackup, to: previousPath) }
            } catch let restoreError {
                throw ConfigurationFailure("Apply failed: \(error.localizedDescription). Restore also failed: \(restoreError.localizedDescription). Backup: \(Self.backupPath(for: path))")
            }
            throw error
        }
    }

    public func applyCaddy(settings: AppSettings, sites: [Site], projects: [AppProject], running: Bool) async throws -> String {
        await acquire(.files)
        defer { release(.files) }
        let renderer = ConfigRenderer(configDirectory: settings.caddyConfigDirectory, frankenphpLogPath: settings.runtimePaths.frankenphpLog)
        let issues = renderer.validationIssues(sites: sites, projects: projects)
        guard issues.isEmpty else { throw ConfigurationFailure(issues.joined(separator: " ")) }
        try renderer.writeSupportFiles()
        let content = renderer.render(sites: sites, projects: projects)
        try await validateCaddy(content, binary: settings.runtimePaths.frankenphpBinary)
        let edited = try Self.keepEditedCopy(of: renderer.caddyfilePath, replacedBy: content)
        try await commit(content: content, path: renderer.caddyfilePath, apply: running ? reload : nil)
        Self.recordWritten(content, path: renderer.caddyfilePath)
        return (running ? "Applied to Caddy" : "Saved • FrankenPHP stopped")
            + (edited.map { Self.editedNotePrefix + $0 } ?? "")
    }

    private static let editedNotePrefix = " • your Caddyfile edits were replaced; copy kept at "

    /// The part of an apply message about replaced edits, for a caller that words the rest itself.
    nonisolated static func editedNote(in message: String) -> String {
        message.range(of: editedNotePrefix).map { String(message[$0.lowerBound...]) } ?? ""
    }

    public func validateCaddy(_ content: String, binary: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("nest-validate-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let candidate = directory.appendingPathComponent("Caddyfile")
        try content.write(to: candidate, atomically: true, encoding: .utf8)
        let result = await command(binary, ["validate", "--config", candidate.path, "--adapter", "caddyfile"])
        guard result.status == 0 else { throw ConfigurationFailure("Invalid Caddy configuration: \(result.output)") }
    }

    public func saveCaddySupport(content: String, path: String, settings: AppSettings, running: Bool, baseline: Baseline? = nil) async throws -> String {
        await acquire(.files)
        defer { release(.files) }
        var config = settings.caddyConfigDirectory
        while config.count > 1 && config.hasSuffix("/") { config.removeLast() }
        let caddyPath = config + "/Caddyfile"
        // Before the first apply there is no Caddyfile yet; check against the one Nest would start with.
        let hasCaddyfile = FileManager.default.fileExists(atPath: caddyPath)
        let active = hasCaddyfile ? try String(contentsOfFile: caddyPath, encoding: .utf8)
            : ConfigRenderer(configDirectory: settings.caddyConfigDirectory, frankenphpLogPath: settings.runtimePaths.frankenphpLog)
                .render(sites: [], projects: [])
        // Validate an isolated copy of all imports; never put a candidate in a live wildcard directory.
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent("nest-editor-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: directory) }
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        // Only these exact live paths are redirected to staged copies. Every other path, such as
        // another file an override imports from the config directory, keeps pointing at the live file.
        var mappings: [(live: String, staged: String)] = []
        for name in ["snippets", "security.conf", "overrides"] {
            let live = config + "/" + name
            let staged = directory.appendingPathComponent(name)
            // Copy the contents of linked directories. Copying a symlink would write the
            // draft through it to the original before validation, backup or conflict checks.
            if fm.fileExists(atPath: live) {
                try fm.copyItem(at: URL(fileURLWithPath: live).resolvingSymlinksInPath(), to: staged)
            } else if name == "snippets" {
                try fm.createDirectory(at: staged, withIntermediateDirectories: true)
            }
            // Redirect the wildcard even when creating the first override.
            mappings.append((live, staged.path))
            // Existing Caddyfiles can use both spellings when the configured
            // directory ends in a slash, e.g. /etc/snippets and /etc//overrides.
            if settings.caddyConfigDirectory != config {
                mappings.append((settings.caddyConfigDirectory + "/" + name, staged.path))
            }
        }
        let relative = path.hasPrefix(config + "/")
            ? String(path.dropFirst(config.count + 1)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            : "external/" + (path as NSString).lastPathComponent
        let draft = directory.appendingPathComponent(relative)
        guard !relative.split(separator: "/").contains(".."),
              draft.resolvingSymlinksInPath().path.hasPrefix(directory.resolvingSymlinksInPath().path + "/") else {
            throw ConfigurationFailure("Cannot safely stage this file. Check the links in your Caddy configuration directory.")
        }
        if !mappings.contains(where: { path == $0.live || path.hasPrefix($0.live + "/") }) {
            mappings.append((path, draft.path))
        }
        try fm.createDirectory(at: draft.deletingLastPathComponent(), withIntermediateDirectories: true)
        try content.write(to: draft, atomically: true, encoding: .utf8)
        let files = fm.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey])
        while let file = files?.nextObject() as? URL {
            if (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
               let text = try? String(contentsOf: file, encoding: .utf8) {
                let redirected = Self.redirectingPaths(in: text, mappings)
                if redirected != text { try redirected.write(to: file, atomically: true, encoding: .utf8) }
            }
        }
        var candidate = Self.redirectingPaths(in: active, mappings)
        // Caddy defers parsing snippet bodies until they are imported. Exercise dormant
        // PHP support files in a validation-only host, never in the saved or reloaded config.
        let probeHost = "nest-validation-\(UUID().uuidString.lowercased()).test"
        // A security header may depend on matchers declared by the PHP template.
        // Use the real template when it imports this file, including for a dormant site.
        let usesTemplate = relative == "snippets/php-app" || (relative == "security.conf" &&
            Self.importsSecurityFile(draft, in: directory.appendingPathComponent("snippets/php-app")))
        if usesTemplate {
            if !active.contains("\nimport php-app ") {
                let root = NestValidation.caddyfileArgument(directory.path)
                candidate += "\nimport php-app \(probeHost) \(root) \(root)\n"
            }
        } else if relative == "security.conf" {
            candidate += "\n\(probeHost) {\n    import \(NestValidation.caddyfileArgument(draft.path))\n}\n"
        }
        try await validateCaddy(candidate, binary: settings.runtimePaths.frankenphpBinary)
        let reload = self.reload
        try await commit(content: content, path: path, baseline: baseline, apply: running && hasCaddyfile ? { _ in try await reload(active) } : nil)
        guard hasCaddyfile else { return "Saved • used once Nest writes your first Caddyfile" }
        return running ? "Saved and applied" : "Saved • FrankenPHP stopped"
    }

    private static func importsSecurityFile(_ file: URL, in snippet: URL) -> Bool {
        guard let text = try? String(contentsOf: snippet, encoding: .utf8) else { return false }
        let paths = [NestValidation.caddyfileArgument(file.path), file.path, "../security.conf", "\"../security.conf\""]
        return text.split(whereSeparator: \.isNewline).contains { line in
            let parts = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard parts.count == 2, parts[0] == "import" else { return false }
            return paths.contains { path in
                parts[1] == path || (parts[1].hasPrefix(path) && parts[1].dropFirst(path.count).first?.isWhitespace == true)
            }
        }
    }

    /// Replaces each live path with its staged copy only where it appears as a whole path, or as
    /// a prefix followed by `/`: `/opt/homebrew/etc2` or `security.conf.bak` are left intact.
    nonisolated static func redirectingPaths(in text: String, _ mappings: [(live: String, staged: String)]) -> String {
        var result = text
        for mapping in mappings.sorted(by: { $0.live.count > $1.live.count }) {
            let pattern = "(?<![A-Za-z0-9._~/-])" + NSRegularExpression.escapedPattern(for: mapping.live) + "(?![A-Za-z0-9._~-])"
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            result = regex.stringByReplacingMatches(
                in: result,
                range: NSRange(result.startIndex..., in: result),
                withTemplate: NSRegularExpression.escapedTemplate(for: mapping.staged)
            )
        }
        return result
    }

    public func applyTunnel(settings: AppSettings, routes: [TunnelRoute], sites: [Site], projects: [AppProject],
                            running: Bool, push: Bool,
                            restart: (() async throws -> Void)? = nil,
                            approvedPreview: TunnelSyncPreview? = nil,
                            recoverConnector: (() async throws -> Void)? = nil,
                            pushConfiguration: (() async throws -> Void)? = nil) async throws -> String {
        try await applyTunnelLocally(settings: settings, routes: routes, sites: sites, projects: projects,
                                     running: running, restart: restart, recoverConnector: recoverConnector)
        // Publishing (DNS records + ingress), not just the ingress push, so the app and nestctl behave alike.
        let pushAction = pushConfiguration ?? {
            try await CloudflareService.publishTunnel(settings: settings.cloudflareSettings, routes: routes, sites: sites, projects: projects, approvedPreview: approvedPreview)
        }
        // A remote push is not rolled back implicitly: report its partial outcome honestly.
        // It runs outside the lock so a slow network never blocks the next local apply.
        if push {
            do { try await pushAction() }
            catch { throw ConfigurationFailure("Local configuration saved\(running ? " and connector restarted" : ""); Cloudflare push failed: \(error.localizedDescription)") }
        }
        return running ? "Applied • connector restarted\(push ? " • pushed to Cloudflare" : "")" : "Saved\(push ? " and pushed" : "") • connector stopped"
    }

    private func applyTunnelLocally(settings: AppSettings, routes: [TunnelRoute], sites: [Site], projects: [AppProject],
                                    running: Bool, restart: (() async throws -> Void)?,
                                    recoverConnector: (() async throws -> Void)?) async throws {
        await acquire(.tunnel)
        defer { release(.tunnel) }
        let renderer = TunnelConfigRenderer(settings: settings.cloudflareSettings)
        let issues = renderer.validationIssues(routes: routes, sites: sites, projects: projects)
        guard issues.isEmpty else { throw ConfigurationFailure(issues.joined(separator: " ")) }
        let content = renderer.render(routes: routes, sites: sites, projects: projects)
        let configPath = settings.cloudflareSettings.configPath
        if let existing = try existingConfiguration(at: configPath, settings: settings.cloudflareSettings,
                                                    servedHostnames: renderer.resolvedRoutes(routes: routes, sites: sites, projects: projects).map(\.hostname)),
           !approvedReplacements.contains(existing.digest) {
            throw existing
        }
        let candidate = FileManager.default.temporaryDirectory.appendingPathComponent("nest-tunnel-\(UUID().uuidString).yaml")
        defer { try? FileManager.default.removeItem(at: candidate) }
        try content.write(to: candidate, atomically: true, encoding: .utf8)
        let check = await command(settings.runtimePaths.cloudflaredBinary, ["--config", candidate.path, "tunnel", "ingress", "validate"])
        guard check.status == 0 else { throw ConfigurationFailure("Invalid tunnel configuration: \(check.output)") }
        // Capture the installed definition before starting a replacement, including when
        // the new config path differs from the one used by the running connector.
        let previous = running && restart == nil ? try await ConnectorRecovery.capture() : nil
        var attemptedRestart = false
        do {
            // The user may have edited or written this file; the previous version lasts only until the next change.
            _ = try Self.keepEditedCopy(of: configPath, replacedBy: content)
            try await commit(content: content, path: configPath, apply: { _ in
                if running {
                    attemptedRestart = true
                    if let restart { try await restart() }
                    else { try await ProcessController.restartConnector(settings: settings) }
                }
            })
        } catch {
            if attemptedRestart {
                do {
                    if let recoverConnector { try await recoverConnector() }
                    else if let previous { try await previous.restore() }
                }
                catch let recoveryError {
                    throw ConfigurationFailure("\(error.localizedDescription). Connector recovery also failed: \(recoveryError.localizedDescription)")
                }
            }
            throw error
        }
        Self.recordWritten(content, path: configPath)
    }

    private var approvedReplacements: Set<String> = []

    /// Allows the next apply to replace exactly the file the user was shown.
    public func approveReplacement(of existing: ExistingTunnelConfiguration) {
        approvedReplacements.insert(existing.digest)
    }

    private func existingConfiguration(at path: String, settings: CloudflareSettings,
                                       servedHostnames: [String]) throws -> ExistingTunnelConfiguration? {
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        let current = try Data(contentsOf: URL(fileURLWithPath: path))
        let text = String(decoding: current, as: UTF8.self)
        if let written = Self.writtenDigest(for: path) {
            if written == Self.digest(current) { return nil }
        } else if TunnelConfigRenderer.isGenerated(text) { return nil }
        return ExistingTunnelConfiguration(text: text, path: path, settings: settings, servedHostnames: servedHostnames)
    }
}
