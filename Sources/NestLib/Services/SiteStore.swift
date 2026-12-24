import Foundation
import Combine

/// The JSON files Nest persists. Save failures are tracked per file so an error in one
/// never blocks, or gets cleared by, work on another.
public enum StoreFile: String, CaseIterable, Sendable {
    case sites, projects, tunnelRoutes, settings

    public var fileName: String {
        switch self {
        case .sites: return "sites.json"
        case .projects: return "projects.json"
        case .tunnelRoutes: return "tunnels.json"
        case .settings: return "settings.json"
        }
    }

    public var label: String {
        switch self {
        case .sites: return "sites"
        case .projects: return "projects"
        case .tunnelRoutes: return "tunnel routes"
        case .settings: return "settings"
        }
    }
}

/// Shared ISO 8601 parsers for stored dates. `ISO8601DateFormatter` is thread-safe for parsing,
/// so the formatters are created once instead of twice per decoded date.
enum StoreDateParser {
    nonisolated(unsafe) static let plain: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    nonisolated(unsafe) static let fractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    /// Nest writes whole seconds (`.iso8601`), so the plain format is tried first.
    static func date(from string: String) -> Date? {
        plain.date(from: string) ?? fractional.date(from: string)
    }
}

/// Persists sites and app settings as JSON in the app support directory.
@MainActor
public final class SiteStore: ObservableObject {
    @Published public var sites: [Site] = []
    @Published public var appProjects: [AppProject] = []
    @Published public var tunnelRoutes: [TunnelRoute] = []
    @Published public var settings: AppSettings
    @Published public private(set) var persistenceErrors: [String] = []
    @Published public private(set) var saveErrors: [StoreFile: String] = [:]

    private let credentialStore: CredentialStore
    private var loadedToken: String?
    private var credentialLoaded = false
    /// Keychain read failures are reported here, not as a save error: nothing failed to save,
    /// and local work (sites, tunnels) does not need the token.
    @Published public private(set) var credentialError: String?
    /// Files that exist but could not be read at all. Nest never overwrites them.
    public private(set) var unreadableFiles: Set<StoreFile> = []
    private var settingsNeedSave = false
    private let readOnly: Bool
    @Published public private(set) var skippedRecords: [StoreFile: [Int]] = [:]
    @Published public private(set) var storageBackups: [StoreFile: URL] = [:]
    private var damagedData: [StoreFile: Data] = [:]

    private var protectedFiles: Set<StoreFile> {
        unreadableFiles.union(skippedRecords.keys)
    }

    private let dataDirectory: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    /// The first current save error, if any file failed to save.
    public var lastSaveError: String? {
        StoreFile.allCases.lazy.compactMap { self.saveErrors[$0] }.first
    }

    /// Files that did not exist when Nest started, unlike ones it could not read.
    private var missingAtLoad: Set<StoreFile> = []
    /// The last settings save stopped at the Keychain, before anything was written.
    private var tokenSaveFailed = false

    public func saveError(_ file: StoreFile) -> String? {
        saveErrors[file]
    }

    /// A failed read is not a failed save, but neither may become live configuration.
    /// Projects count: their local domains are Caddy routes, which an unreadable file would drop.
    public var caddyConfigurationError: String? {
        configurationError(for: [.sites, .projects, .settings])
    }

    public var tunnelConfigurationError: String? {
        configurationError(for: Set(StoreFile.allCases))
    }

    private func configurationError(for files: Set<StoreFile>) -> String? {
        let unreadable = StoreFile.allCases.filter { files.contains($0) && unreadableFiles.contains($0) }
        if !unreadable.isEmpty {
            return "Cannot apply configuration: \(unreadable.map(\.fileName).joined(separator: ", ")) could not be read. \(recoveryAdvice(for: unreadable))"
        }
        if let file = StoreFile.allCases.first(where: { files.contains($0) && skippedRecords[$0] != nil }) {
            return "Some records in \(file.fileName) could not be read. Review them in Settings → Environment → Storage before applying."
        }
        // A refused Keychain leaves the settings in use exactly as they are on disk, and the token
        // means nothing to Caddy, so sites keep applying.
        let concerned = StoreFile.allCases.filter { files.contains($0) && !($0 == .settings && tokenSaveFailed && !files.contains(.tunnelRoutes)) }
        return concerned.compactMap { saveErrors[$0] }.first
    }

    private enum StoreSource {
        case envelope
        case legacy
        /// Some records could not be decoded: the file on disk is still the only complete copy.
        case partial
    }

    private struct LoadedValue<T> {
        var value: T
        var source: StoreSource
    }

    /// Decodes every readable element and counts the rest, so one bad record cannot empty a list.
    private struct LossyArray<Element: Decodable>: Decodable {
        var elements: [Element] = []
        var skipped: [Int] = []

        init(from decoder: Decoder) throws {
            var container = try decoder.unkeyedContainer()
            while !container.isAtEnd {
                if let element = try? container.decode(Element.self) {
                    elements.append(element)
                } else {
                    _ = try container.decode(SkippedValue.self)
                    skipped.append(container.currentIndex) // One based position after consuming the record.
                }
            }
        }
    }

    private struct SkippedValue: Decodable {
        init(from decoder: Decoder) throws {}
    }

    private struct LossyEnvelope<Element: Decodable>: Decodable {
        var schemaVersion: Int
        var payload: LossyArray<Element>
    }

    /// `loadsCredential: false` defers the Keychain read until `loadCredentialIfNeeded()`;
    /// nestctl uses it so commands that never need the token do not trigger Keychain prompts.
    public convenience init(loadsCredential: Bool = true, readOnly: Bool = false) {
        if let directory = AppSettings.reviewDirectory {
            self.init(dataDirectory: URL(fileURLWithPath: directory), defaults: AppSettings(caddyConfigDirectory: directory + "/caddy"), runOneTimeMigrations: false, credentialStore: MemoryCredentialStore(), readOnly: readOnly)
            return
        }
        if !readOnly { AppSettings.prepareStorage() }
        self.init(
            dataDirectory: URL(fileURLWithPath: AppSettings.nestDataDirectory),
            defaults: readOnly ? AppSettings() : AppSettings.defaultSettings(),
            runOneTimeMigrations: loadsCredential && !readOnly,
            loadsCredential: loadsCredential && !readOnly,
            readOnly: readOnly
        )
    }

    /// `defaults` is only evaluated when no settings file exists, since detection launches FrankenPHP.
    public init(
        dataDirectory: URL,
        defaults: @autoclosure () -> AppSettings = AppSettings.defaultSettings(),
        runOneTimeMigrations: Bool = true,
        credentialStore: CredentialStore? = nil,
        loadsCredential: Bool = true,
        readOnly: Bool = false
    ) {
        self.readOnly = readOnly
        self.credentialStore = credentialStore ?? (runOneTimeMigrations || !loadsCredential ? KeychainCredentialStore() as CredentialStore : MemoryCredentialStore())
        var initialPersistenceErrors: [String] = []
        let fm = FileManager.default
        do {
            if !readOnly { try fm.createDirectory(at: dataDirectory, withIntermediateDirectories: true) }
        } catch {
            initialPersistenceErrors.append("Cannot create Nest data directory: \(error.localizedDescription)")
        }

        self.dataDirectory = dataDirectory

        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        self.encoder = enc

        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let dateString = try container.decode(String.self)
            if let date = StoreDateParser.date(from: dateString) { return date }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Cannot decode date: \(dateString)")
        }
        self.decoder = dec

        self.settings = AppSettings()
        self.persistenceErrors = initialPersistenceErrors

        if !loadSettings() {
            settings = defaults()
            // Persist first-launch detection (which launches FrankenPHP) instead of repeating it on
            // every start. An unreadable file is never overwritten.
            if !unreadableFiles.contains(.settings) {
                settingsNeedSave = true
            }
        }
        if loadsCredential && !readOnly {
            loadCredentialIfNeeded()
        }
        loadSites()
        loadProjects()
        loadTunnelRoutes()
        backUpRoutesBeforeUnlinking()
        reconcileTunnelLinks()
        if runOneTimeMigrations && !readOnly {
            runOneTimeMindMigrationIfNeeded()
        }
    }

    /// Loads the Cloudflare token once, then saves any settings migration found at load.
    /// Settings are never written before this: saving would strip a legacy plaintext token
    /// before it reached the Keychain.
    public func loadCredentialIfNeeded() {
        guard !credentialLoaded else { return }
        credentialLoaded = true
        loadCredential()
        if !readOnly, settingsNeedSave, saveErrors[.settings] == nil, credentialError == nil {
            saveSettings()
        }
    }

    // MARK: - Persistence

    private func url(for file: StoreFile) -> URL {
        dataDirectory.appendingPathComponent(file.fileName)
    }

    private func loadSites() {
        guard let result = loadStoredArray(Site.self, file: .sites) else { return }
        let (unique, changed) = Self.deduplicatingIDs(result.value, id: \.id)
        // Earlier versions accepted `~/www/shop`, which Caddy cannot serve.
        sites = unique.map { site in
            var site = site
            site.rootPath = NestValidation.expandedPath(site.rootPath)
            return site
        }
        if shouldRewriteAtLoad(result, idsChanged: changed || sites != unique) {
            saveSites()
        }
    }

    @discardableResult
    private func saveSites() -> Bool {
        saveEncodable(sites, file: .sites)
    }

    private func loadProjects() {
        guard let result = loadStoredArray(AppProject.self, file: .projects) else { return }
        let (unique, changed) = Self.deduplicatingIDs(result.value, id: \.id, key: AppProject.sanitizedID)
        appProjects = unique
        if changed {
            recordPersistenceError("Some projects shared an ID (and so a launch agent and log file); the duplicates were given new IDs.")
        }
        if shouldRewriteAtLoad(result, idsChanged: changed) {
            saveProjects()
        }
    }

    @discardableResult
    private func saveProjects() -> Bool {
        saveEncodable(appProjects, file: .projects)
    }

    private func loadTunnelRoutes() {
        guard let result = loadStoredArray(TunnelRoute.self, file: .tunnelRoutes) else { return }
        let (unique, changed) = Self.deduplicatingIDs(result.value, id: \.id)
        tunnelRoutes = unique
        if shouldRewriteAtLoad(result, idsChanged: changed) {
            saveTunnelRoutes()
        }
    }

    @discardableResult
    private func saveTunnelRoutes() -> Bool {
        saveEncodable(tunnelRoutes, file: .tunnelRoutes)
    }

    private static let legacyCloudflaredLog = "/opt/homebrew/var/log/cloudflared.log"

    /// Returns whether settings were loaded from disk. Migrations are saved once the token is known.
    private func loadSettings() -> Bool {
        guard let result = loadStoredSettings() else { return false }
        settings = result.value
        if readOnly { return true }
        // Only empty fields are detected: the required FrankenPHP binary on every launch (a cheap
        // file check), optional paths and php.ini (which launches FrankenPHP) only once.
        let current = settings.runtimePaths
        let detectOptional = !settings.hasDetectedRuntimePaths
        var migratedRuntimePaths = current.fillingMissingValues(
            from: RuntimePaths.detectDefaults(missingFrom: current, includingOptional: detectOptional)
        )
        if migratedRuntimePaths.cloudflaredLog == Self.legacyCloudflaredLog {
            migratedRuntimePaths.cloudflaredLog = RuntimePaths.defaultCloudflaredLog
        }
        if migratedRuntimePaths != settings.runtimePaths {
            settings.runtimePaths = migratedRuntimePaths
            settingsNeedSave = true
        }
        if detectOptional {
            settings.hasDetectedRuntimePaths = true
            settingsNeedSave = true
        }
        if result.source == .legacy {
            settingsNeedSave = true
        }
        return true
    }

    @discardableResult
    public func saveSettings() -> Bool {
        persistSettings(settings)
    }

    /// Saves `candidate` and only then publishes it, so a failed save leaves memory matching disk.
    @discardableResult
    private func persistSettings(_ candidate: AppSettings) -> Bool {
        guard !readOnly else { return false }
        let token = candidate.cloudflareSettings.apiToken
        let previousToken = loadedToken
        do {
            if loadedToken == nil && token.isEmpty {
                throw ConfigurationFailure("The Cloudflare token could not be loaded. Reopen Nest to retry Keychain access before saving settings.")
            }
            if loadedToken != token {
                try credentialStore.save(token)
                loadedToken = token
            }
        } catch {
            saveErrors[.settings] = error.localizedDescription
            tokenSaveFailed = true
            recordPersistenceError(error.localizedDescription)
            return false
        }
        tokenSaveFailed = false
        guard saveEncodable(candidate, file: .settings) else {
            // Put the previous token back so the Keychain matches the settings still in use.
            if let previousToken, previousToken != loadedToken {
                do {
                    try credentialStore.save(previousToken)
                    loadedToken = previousToken
                } catch {
                    recordPersistenceError(error.localizedDescription)
                }
            }
            return false
        }
        if settings != candidate {
            settings = candidate
        }
        settingsNeedSave = false
        return true
    }

    private func loadCredential() {
        let legacy = settings.cloudflareSettings.apiToken
        if !legacy.isEmpty {
            if readOnly { loadedToken = legacy; return }
            do {
                try credentialStore.save(legacy)
                loadedToken = legacy
                saveSettings() // Remove plaintext only after Keychain succeeds.
            } catch {
                // The plaintext token stays on disk, so settings must not be saved until this works.
                saveErrors[.settings] = error.localizedDescription
                tokenSaveFailed = true
                recordPersistenceError(error.localizedDescription)
            }
        } else {
            do {
                let token = try credentialStore.load()
                settings.cloudflareSettings.apiToken = token
                loadedToken = token
            } catch {
                credentialError = error.localizedDescription
                recordPersistenceError(error.localizedDescription)
            }
        }
    }

    private func readStoredData(_ file: StoreFile) -> Data? {
        do {
            return try Data(contentsOf: url(for: file))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            missingAtLoad.insert(file)
            return nil
        } catch {
            markUnreadable(file, reason: "Cannot read \(file.label): \(error.localizedDescription).", backup: false)
            return nil
        }
    }

    /// A file written by Nest is always an envelope; never reinterpret one as a legacy payload.
    private func isEnvelope(_ object: [String: Any]) -> Bool {
        return object["schemaVersion"] != nil || object["payload"] != nil
    }

    private func isSupportedSchema(_ version: Int, file: StoreFile) -> Bool {
        guard version <= StoreSchema.currentVersion else {
            markUnreadable(file, reason: "Cannot decode \(file.label): schema version \(version) is newer than supported version \(StoreSchema.currentVersion).")
            return false
        }
        return true
    }

    private func loadStoredSettings() -> LoadedValue<AppSettings>? {
        let file = StoreFile.settings
        guard let data = readStoredData(file) else { return nil }
        do {
            let envelope = try decoder.decode(StoreEnvelope<AppSettings>.self, from: data)
            guard isSupportedSchema(envelope.schemaVersion, file: file) else { return nil }
            return LoadedValue(value: envelope.payload, source: .envelope)
        } catch let envelopeError {
            if let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               !isEnvelope(object), let legacy = try? decoder.decode(AppSettings.self, from: data) {
                if readOnly { return LoadedValue(value: legacy, source: .legacy) }
                let backupMessage = backupFile(url(for: file), suffix: "legacy")
                recordPersistenceError("Migrated legacy \(file.label) storage to schema version \(StoreSchema.currentVersion). \(backupMessage)")
                return LoadedValue(value: legacy, source: .legacy)
            }
            markUnreadable(file, reason: "Cannot decode \(file.label): \(envelopeError.localizedDescription).")
            return nil
        }
    }

    private func loadStoredArray<Element: Codable>(_ type: Element.Type, file: StoreFile) -> LoadedValue<[Element]>? {
        guard let data = readStoredData(file) else { return nil }
        let envelopeError: Error
        do {
            let envelope = try decoder.decode(StoreEnvelope<[Element]>.self, from: data)
            guard isSupportedSchema(envelope.schemaVersion, file: file) else { return nil }
            return LoadedValue(value: envelope.payload, source: .envelope)
        } catch {
            envelopeError = error
        }

        if let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], isEnvelope(object) {
            if let partial = try? decoder.decode(LossyEnvelope<Element>.self, from: data) {
                guard isSupportedSchema(partial.schemaVersion, file: file) else { return nil }
                return lossyLoad(partial.payload, file: file, source: .envelope)
            }
        } else if let legacy = try? decoder.decode([Element].self, from: data) {
            if readOnly { return LoadedValue(value: legacy, source: .legacy) }
            let backupMessage = backupFile(url(for: file), suffix: "legacy")
            recordPersistenceError("Migrated legacy \(file.label) storage to schema version \(StoreSchema.currentVersion). \(backupMessage)")
            return LoadedValue(value: legacy, source: .legacy)
        } else if let partial = try? decoder.decode(LossyArray<Element>.self, from: data) {
            return lossyLoad(partial, file: file, source: .legacy)
        }

        markUnreadable(file, reason: "Cannot decode \(file.label): \(envelopeError.localizedDescription).")
        return nil
    }

    /// Readable records are kept in memory, but a partial load is never written back at launch.
    /// When no record at all could be read, the file is treated as unreadable so that no later
    /// save can replace every record with an empty or brand-new list.
    private func lossyLoad<Element>(_ partial: LossyArray<Element>, file: StoreFile, source: StoreSource) -> LoadedValue<[Element]>? {
        guard !partial.skipped.isEmpty else { return LoadedValue(value: partial.elements, source: source) }
        guard !partial.elements.isEmpty else {
            markUnreadable(file, reason: "Cannot decode any of the \(partial.skipped.count) \(file.label) record(s).")
            return nil
        }
        reportSkippedRecords(partial.skipped, file: file)
        return LoadedValue(value: partial.elements, source: .partial)
    }

    /// Rewrites a file at load only when every record on disk survives the rewrite.
    private func shouldRewriteAtLoad<T>(_ result: LoadedValue<T>, idsChanged: Bool) -> Bool {
        !readOnly && (result.source == .legacy || (idsChanged && result.source != .partial))
    }

    private func reportSkippedRecords(_ positions: [Int], file: StoreFile) {
        let count = positions.count
        skippedRecords[file] = positions
        damagedData[file] = try? Data(contentsOf: url(for: file))
        let backupMessage = backupFile(url(for: file), suffix: "invalid")
        recordPersistenceError("\(count) \(file.label) record(s) could not be read and were skipped. \(backupMessage)")
    }

    /// Storage can recover a list that has a backup. Settings, and files that couldn't be copied,
    /// have to be repaired by hand.
    private func recoveryAdvice(for files: [StoreFile]) -> String {
        let byHand = files.filter { $0 == .settings || storageBackups[$0] == nil }
        guard !byHand.isEmpty else { return "Recover \(files.count == 1 ? "it" : "them") in Settings → Environment → Storage." }
        return "Repair \(byHand.map { url(for: $0).path }.joined(separator: " and ")), or move \(byHand.count == 1 ? "it" : "them") somewhere else, then reopen Nest."
    }

    private func markUnreadable(_ file: StoreFile, reason: String, backup: Bool = true) {
        unreadableFiles.insert(file)
        if backup { damagedData[file] = try? Data(contentsOf: url(for: file)) }
        let backupMessage = backup ? " " + backupFile(url(for: file), suffix: "invalid") : ""
        recordPersistenceError("\(reason)\(backupMessage) Nest will not overwrite \(file.fileName) until it can be read again. \(recoveryAdvice(for: [file]))")
    }

    @discardableResult
    private func saveEncodable<T: Codable>(_ value: T, file: StoreFile) -> Bool {
        guard !readOnly else { return false }
        if skippedRecords[file] != nil {
            saveErrors[file] = "Review skipped records in \(file.fileName) under Settings → Environment → Storage before saving."
            return false
        }
        guard !unreadableFiles.contains(file) else {
            let message = "Cannot save \(file.label): \(file.fileName) could not be read when Nest started, so it was not overwritten. \(recoveryAdvice(for: [file]))"
            saveErrors[file] = message
            recordPersistenceError(message)
            return false
        }
        do {
            let envelope = StoreEnvelope(payload: value)
            let data = try encoder.encode(envelope)
            try data.write(to: url(for: file), options: .atomic)
            saveErrors[file] = nil
            return true
        } catch {
            let message = "Cannot save \(file.label): \(error.localizedDescription)"
            saveErrors[file] = message
            recordPersistenceError(message)
            return false
        }
    }

    /// A legacy token must stay in the original until the Keychain write succeeds.
    /// Never duplicate it into a migration or recovery backup.
    private func settingsBackup(_ data: Data) throws -> Data {
        var containsToken = false
        func removingToken(_ value: Any) -> Any {
            if let object = value as? [String: Any] {
                if object["apiToken"] != nil { containsToken = true }
                return object.filter { $0.key != "apiToken" }.mapValues(removingToken)
            }
            if let items = value as? [Any] { return items.map(removingToken) }
            return value
        }
        let sanitized = removingToken(try JSONSerialization.jsonObject(with: data))
        guard containsToken else { return data }
        return try JSONSerialization.data(withJSONObject: sanitized, options: [.prettyPrinted, .sortedKeys])
    }

    /// Backs up `url` once per distinct content: a file that stays broken across launches
    /// (until it is next saved) reuses its existing backup instead of adding one per launch.
    private func backupFile(_ url: URL, suffix: String) -> String {
        if readOnly { return "Read only inspection. No files were changed." }
        let file = StoreFile.allCases.first { $0.fileName == url.lastPathComponent }
        let directory = url.deletingLastPathComponent()
        let prefix = "\(url.lastPathComponent).\(suffix)-"
        let bytes: Data
        do {
            let original = try Data(contentsOf: url)
            bytes = file == .settings ? try settingsBackup(original) : original
        } catch {
            return "Could not safely back up \(url.lastPathComponent). The original file is unchanged."
        }
        if let existing = existingBackup(matching: bytes, in: directory, prefix: prefix) {
            if let file { storageBackups[file] = existing }
            return "A backup of this version already exists at \(existing.path)."
        }

        let timestamp = StoreDateParser.plain.string(from: Date())
            .replacingOccurrences(of: ":", with: "-")
        let backupURL = directory.appendingPathComponent("\(prefix)\(timestamp)-\(UUID().uuidString.prefix(8))")

        do {
            if file == .settings {
                try bytes.write(to: backupURL, options: .withoutOverwriting)
            } else {
                try FileManager.default.copyItem(at: url, to: backupURL)
            }
            if let file { storageBackups[file] = backupURL }
            return "A backup was written to \(backupURL.path)."
        } catch {
            return "Could not back up the \(suffix) file: \(error.localizedDescription)."
        }
    }

    private func existingBackup(matching bytes: Data, in directory: URL, prefix: String) -> URL? {
        func fileSize(_ url: URL) -> Int? { try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return nil }
        // Compare sizes first so only plausible matches are read.
        let sameSize = names.filter { $0.hasPrefix(prefix) }.sorted()
            .map { directory.appendingPathComponent($0) }
            .filter { fileSize($0) == bytes.count }
        return sameSize.first { (try? Data(contentsOf: $0)) == bytes }
    }

    /// With no replacement the user explicitly accepts the readable subset. A replacement must
    /// be a complete, decodable list. Never replace a different file repaired outside Nest.
    public func recoverRecords(_ file: StoreFile, from replacement: URL? = nil,
                               projectInUse: (AppProject) -> Bool = { project in
                                   AppSettings.reviewDirectory == nil &&
                                       ProjectLifecycleService().hasInstalledAgent(ProjectLaunchPlanner.statusPlan(for: project))
                               }) throws {
        guard !readOnly, file != .settings, let damaged = damagedData[file],
              let backup = storageBackups[file], try Data(contentsOf: backup) == damaged else {
            throw ConfigurationFailure("An intact backup of the original file is required for recovery.")
        }
        let source = try replacement.map { try Data(contentsOf: $0) }
        func records<T: Codable>(_ existing: [T]) throws -> [T] {
            guard let source else {
                guard skippedRecords[file] != nil, !existing.isEmpty else {
                    throw ConfigurationFailure("Choose a complete backup to restore.")
                }
                return existing
            }
            if let envelope = try? decoder.decode(StoreEnvelope<[T]>.self, from: source),
               envelope.schemaVersion <= StoreSchema.currentVersion { return envelope.payload }
            if let legacy = try? decoder.decode([T].self, from: source) { return legacy }
            throw ConfigurationFailure("This is not a readable backup of \(file.fileName).")
        }
        func restore<T: Codable>(_ values: [T]) throws {
            let bytes = try encoder.encode(StoreEnvelope(payload: values))
            guard try Data(contentsOf: url(for: file)) == damaged else {
                throw ConfigurationFailure("The original file has changed. Reopen Nest to use the latest version.")
            }
            try bytes.write(to: url(for: file), options: .atomic)
        }
        switch file {
        case .sites:
            let list = Self.deduplicatingIDs(try records(sites), id: \.id).0
            try restore(list)
            sites = list
        case .projects:
            let list = Self.deduplicatingIDs(try records(appProjects), id: \.id, key: AppProject.sanitizedID).0
            // A replacement may remove or redefine a readable project. Keep its old identity
            // available until the user removes the corresponding login job in Projects.
            let replacements = Dictionary(uniqueKeysWithValues: list.map { ($0.id, $0) })
            for old in appProjects {
                if let new = replacements[old.id], !ProjectLaunchPlanner.requiresRestart(from: old, to: new) { continue }
                if projectInUse(old) {
                    throw ConfigurationFailure("Stop \(old.name) in Projects before restoring projects.json. Its current job would lose its saved definition.")
                }
            }
            try restore(list)
            appProjects = list
        case .tunnelRoutes:
            let list = Self.deduplicatingIDs(try records(tunnelRoutes), id: \.id).0
            try restore(list)
            tunnelRoutes = list
        case .settings: return
        }
        damagedData[file] = nil
        storageBackups[file] = nil
        unreadableFiles.remove(file)
        skippedRecords[file] = nil
        saveErrors[file] = nil
        persistenceErrors.removeAll { $0.contains(backup.path) || $0.contains(url(for: file).path) }
        reconcileTunnelLinks()
    }

    private func recordPersistenceError(_ message: String) {
        guard !persistenceErrors.contains(message) else { return }
        persistenceErrors.append(message)
    }

    // MARK: - Identity

    /// Returns `base`, or `base-2`, `base-3`… whichever is not already taken (compared via `key`).
    static func uniqueID(base: String, taken: Set<String>, key: (String) -> String = { $0 }) -> String {
        if !taken.contains(key(base)) { return base }
        var suffix = 2
        while taken.contains(key("\(base)-\(suffix)")) { suffix += 1 }
        return "\(base)-\(suffix)"
    }

    /// Later records that repeat an earlier ID get a fresh suffix; the first keeps its ID.
    static func deduplicatingIDs<T>(_ items: [T], id: WritableKeyPath<T, String>, key: (String) -> String = { $0 }) -> ([T], Bool) {
        var taken = Set(items.map { key($0[keyPath: id]) })
        var seen: Set<String> = []
        var result = items
        var changed = false
        for index in result.indices {
            let current = result[index][keyPath: id]
            if !current.isEmpty, seen.insert(key(current)).inserted { continue }
            let replacement = uniqueID(base: current.isEmpty ? UUID().uuidString.lowercased() : current, taken: taken, key: key)
            result[index][keyPath: id] = replacement
            taken.insert(key(replacement))
            seen.insert(key(replacement))
            changed = true
        }
        return (result, changed)
    }

    private func normalizedSite(_ site: Site) -> Site {
        var updated = site
        updated.name = NestValidation.normalizedName(site.name)
        updated.domain = NestValidation.normalizedDomain(site.domain, defaultTLD: "test")
        updated.rootPath = NestValidation.expandedPath(site.rootPath)
        updated.documentRoot = NestValidation.normalizedRelativePath(site.documentRoot)
        return updated
    }

    private func normalizedProject(_ project: AppProject) -> AppProject {
        var updated = project
        updated.name = NestValidation.normalizedName(project.name)
        updated.hostname = NestValidation.normalizedDomain(project.hostname)
        updated.localDomain = NestValidation.normalizedLocalDomain(project.localDomain)
        updated.directory = NestValidation.expandedPath(project.directory)
        updated.command = project.command.trimmingCharacters(in: .whitespacesAndNewlines)
        return updated
    }

    // MARK: - Site CRUD

    // Every mutation saves the candidate list first and publishes it only once it is durable,
    // so a failed save leaves memory matching disk; `saveError(_:)` says why it failed.

    /// Persist both sides of a relationship before observers can apply either of them.
    /// Keep the exact original bytes so a failed route save also preserves the original timestamp.
    private func saveWithRoutes<T: Codable>(_ values: T, file: StoreFile, routes: [TunnelRoute]) -> Bool {
        guard routes != tunnelRoutes else { return saveEncodable(values, file: file) }
        let original: Data?
        do {
            original = try Data(contentsOf: url(for: file))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            original = nil
        } catch {
            saveErrors[file] = "Could not read \(file.fileName) before saving. \(error.localizedDescription)"
            return false
        }
        guard saveEncodable(values, file: file) else { return false }
        guard saveEncodable(routes, file: .tunnelRoutes) else {
            do {
                if let original { try original.write(to: url(for: file), options: .atomic) }
                else { try FileManager.default.removeItem(at: url(for: file)) }
            } catch {
                markUnreadable(file, reason: "Could not roll back \(file.fileName). \(error.localizedDescription)")
            }
            return false
        }
        tunnelRoutes = routes
        return true
    }

    @discardableResult
    private func commitSites(_ candidate: [Site], routes: [TunnelRoute]? = nil) -> Bool {
        let linked = resolvedLinks(routes ?? tunnelRoutes, sites: candidate, projects: appProjects)
        guard saveWithRoutes(candidate, file: .sites, routes: linked) else { return false }
        sites = candidate
        return true
    }

    @discardableResult
    private func commitProjects(_ candidate: [AppProject], routes: [TunnelRoute]? = nil) -> Bool {
        let linked = resolvedLinks(routes ?? tunnelRoutes, sites: sites, projects: candidate)
        guard saveWithRoutes(candidate, file: .projects, routes: linked) else { return false }
        appProjects = candidate
        return true
    }

    @discardableResult
    private func commitTunnelRoutes(_ candidate: [TunnelRoute]) -> Bool {
        let linked = resolvedLinks(candidate, sites: sites, projects: appProjects)
        guard saveEncodable(linked, file: .tunnelRoutes) else { return false }
        tunnelRoutes = linked
        return true
    }

    public func addSite(name: String, domain: String, rootPath: String, documentRoot: String) -> Site {
        let site = Site(
            name: NestValidation.normalizedName(name),
            domain: NestValidation.normalizedDomain(domain, defaultTLD: "test"),
            rootPath: NestValidation.expandedPath(rootPath),
            documentRoot: NestValidation.normalizedRelativePath(documentRoot)
        )
        guard commitSites(sites + [site]) else { return site }
        return site
    }

    @discardableResult
    public func updateSite(_ site: Site) -> Bool {
        guard let index = sites.firstIndex(where: { $0.id == site.id }) else { return false }
        let previousDomain = sites[index].domain
        var updated = normalizedSite(site)
        updated.updatedAt = Date()
        var candidate = sites
        candidate[index] = updated
        guard previousDomain != updated.domain else { return commitSites(candidate) }
        guard canChangeRouteOwners() else { return false }
        var routes = tunnelRoutes
        for index in routes.indices where routes[index].followsSite(previousDomain) {
            routes[index].linkedSiteDomain = updated.domain
            routes[index].localDomain = updated.domain
        }
        return commitSites(candidate, routes: routes)
    }

    private func canChangeRouteOwners() -> Bool {
        guard protectedFiles.contains(.tunnelRoutes) else { return true }
        saveErrors[.tunnelRoutes] = "Recover tunnels.json in Settings → Environment → Storage before changing linked sites or projects."
        return false
    }

    @discardableResult
    public func deleteSite(id: String) -> Bool {
        guard let site = sites.first(where: { $0.id == id }), canChangeRouteOwners() else { return false }
        let routes = tunnelRoutes.map { $0.followsSite(site.domain) ? $0.disconnected() : $0 }
        return commitSites(sites.filter { $0.id != id }, routes: routes)
    }

    /// Returns false when the change could not be saved, or when the site cannot run: an
    /// invalid site, or a second running site on the same domain, would block every Caddy
    /// apply. Such a site can still be stopped.
    @discardableResult
    public func setSiteStatus(id: String, status: SiteStatus) -> Bool {
        guard let index = sites.firstIndex(where: { $0.id == id }) else { return false }
        if status == .running, !runIssues(for: sites[index]).isEmpty { return false }
        var candidate = sites
        candidate[index].status = status
        candidate[index].updatedAt = Date()
        return commitSites(candidate)
    }

    /// Why `site` cannot be switched on; empty when it can.
    public func runIssues(for site: Site) -> [String] {
        var issues = NestValidation.siteIssues(site)
        if sites.contains(where: { $0.id != site.id && $0.status == .running && $0.domain == site.domain }) {
            issues.append("Another running site already uses \(site.domain).")
        }
        if let project = project(forLocalDomain: site.domain) {
            issues.append("The project '\(project.name)' already uses \(site.domain).")
        }
        return issues
    }

    public func site(forDomain domain: String) -> Site? {
        sites.first { $0.domain == domain }
    }

    public var runningSites: [Site] {
        sites.filter { $0.status == .running }
    }

    // MARK: - Project CRUD

    public func addProject(name: String, hostname: String, directory: String, port: Int, command: String, localDomain: String? = nil) -> AppProject {
        // The ID names the launch agent and log file, so it must never collide with another project's.
        let base = AppProject.defaultID(from: name)
        let project = AppProject(
            id: Self.uniqueID(base: base.isEmpty ? UUID().uuidString.lowercased() : base,
                              taken: Set(appProjects.map(\.sanitizedID)), key: AppProject.sanitizedID),
            name: NestValidation.normalizedName(name),
            hostname: NestValidation.normalizedDomain(hostname),
            directory: NestValidation.expandedPath(directory),
            port: port,
            command: command.trimmingCharacters(in: .whitespacesAndNewlines),
            localDomain: NestValidation.normalizedLocalDomain(localDomain)
        )
        // Publish the project only once it is durable; on failure `saveError(.projects)` says why.
        guard commitProjects(appProjects + [project]) else { return project }
        return project
    }

    /// Returns false, leaving the stored project unchanged, when it could not be saved.
    @discardableResult
    public func updateProject(_ project: AppProject) -> Bool {
        guard let index = appProjects.firstIndex(where: { $0.id == project.id }) else { return false }
        var updated = normalizedProject(project)
        updated.updatedAt = Date()
        var candidate = appProjects
        candidate[index] = updated
        guard commitProjects(candidate) else { return false }
        return true
    }

    /// Returns false, leaving the project listed, when the change could not be saved.
    @discardableResult
    public func deleteProject(id: String) -> Bool {
        guard canChangeRouteOwners() else { return false }
        let routes = tunnelRoutes.map { $0.linkedProjectID == id ? $0.disconnected() : $0 }
        return commitProjects(appProjects.filter { $0.id != id }, routes: routes)
    }

    public func project(forHostname hostname: String) -> AppProject? {
        appProjects.first { $0.hostname == hostname }
    }

    public func project(forLocalDomain domain: String) -> AppProject? {
        appProjects.first { $0.localDomain == domain }
    }

    public func project(id: String?) -> AppProject? {
        guard let id else { return nil }
        return appProjects.first { $0.id == id }
    }

    // MARK: - Tunnel CRUD

    /// Returns false, leaving the routes unchanged, when the change could not be saved.
    @discardableResult
    public func addTunnelRoute(_ route: TunnelRoute) -> Bool {
        var route = NestValidation.normalizedTunnelRoute(route)
        let taken = Set(tunnelRoutes.map(\.id))
        if route.id.isEmpty || taken.contains(route.id) {
            route.id = Self.uniqueID(base: route.id.isEmpty ? UUID().uuidString : route.id, taken: taken)
        }
        guard commitTunnelRoutes(tunnelRoutes + [route]) else { return false }
        return true
    }

    /// Returns false, leaving the stored route unchanged, when it could not be saved.
    @discardableResult
    public func updateTunnelRoute(_ route: TunnelRoute) -> Bool {
        guard let index = tunnelRoutes.firstIndex(where: { $0.id == route.id }) else { return false }
        var updated = NestValidation.normalizedTunnelRoute(route)
        updated.updatedAt = Date()
        var candidate = tunnelRoutes
        candidate[index] = updated
        guard commitTunnelRoutes(candidate) else { return false }
        return true
    }

    /// Returns false, leaving the route listed, when the change could not be saved.
    @discardableResult
    public func deleteTunnelRoute(id: String) -> Bool {
        commitTunnelRoutes(tunnelRoutes.filter { $0.id != id })
    }

    public func tunnelRoute(forHostname hostname: String) -> TunnelRoute? {
        tunnelRoutes.first { $0.publicHostname == hostname }
    }

    /// Returns false, leaving the routes unchanged, when the change could not be saved.
    @discardableResult
    public func replaceTunnelRoutes(_ routes: [TunnelRoute]) -> Bool {
        guard commitTunnelRoutes(Self.deduplicatingIDs(routes.map(NestValidation.normalizedTunnelRoute), id: \.id).0) else { return false }
        return true
    }

    @discardableResult
    public func replaceCloudflareSettings(_ cloudflareSettings: CloudflareSettings) -> Bool {
        var candidate = settings
        candidate.cloudflareSettings = NestValidation.normalizedCloudflareSettings(cloudflareSettings)
        return persistSettings(candidate)
    }

    public func exportCloudflareSettings() throws -> Data {
        try encoder.encode(settings.cloudflareSettings)
    }

    /// Replaces the Cloudflare settings with an exported file. A file that sets none of the
    /// known non-secret fields (for example a Sites export) is rejected rather than blanking
    /// the tunnel configuration.
    public func importCloudflareSettings(from data: Data) throws {
        let imported: CloudflareSettings
        do {
            imported = NestValidation.normalizedCloudflareSettings(try decoder.decode(CloudflareSettings.self, from: data))
        } catch {
            throw ConfigurationFailure("This file is not a Cloudflare settings export: \(error.localizedDescription)")
        }
        guard imported.hasNonSecretValues else {
            throw ConfigurationFailure("This file is not a Cloudflare settings export: it sets none of \(CloudflareSettings.nonSecretKeyNames.joined(separator: ", ")). Nothing was imported.")
        }
        var merged = imported
        if merged.apiToken.isEmpty { merged.apiToken = settings.cloudflareSettings.apiToken }
        var candidate = settings
        candidate.cloudflareSettings = merged
        guard persistSettings(candidate) else { throw ConfigurationFailure(saveError(.settings) ?? "Could not save imported settings.") }
    }

    /// Applies a Mind import all-or-nothing: projects, routes and settings are saved in that
    /// order and nothing is published unless every save succeeds (earlier files are rolled back).
    /// Cloudflare values only fill fields that are empty in Nest; a stored token is never cleared.
    public func applyMindImport(_ payload: MindImportPayload) -> MindImportSummary {
        var importedProjects = 0
        var importedRoutes = 0
        var updatedProjects = appProjects.map(normalizedProject)
        var updatedRoutes = tunnelRoutes.map(NestValidation.normalizedTunnelRoute)
        var projectIndices: [String: Int] = [:]

        for project in payload.projects.map(normalizedProject) {
            if let index = updatedProjects.firstIndex(where: { $0.hostname == project.hostname })
                ?? updatedProjects.firstIndex(where: { $0.id == project.id }) {
                var replacement = project
                replacement.id = updatedProjects[index].id
                replacement.createdAt = updatedProjects[index].createdAt
                replacement.localDomain = project.localDomain ?? updatedProjects[index].localDomain
                if project.command.isEmpty { replacement.command = updatedProjects[index].command }
                if project.directory.isEmpty { replacement.directory = updatedProjects[index].directory }
                updatedProjects[index] = replacement
                projectIndices[project.id] = index
            } else {
                projectIndices[project.id] = updatedProjects.count
                updatedProjects.append(project)
                importedProjects += 1
            }
        }

        // A hostname match retains Nest's ID. A new project can also receive a suffix
        // if its launch agent label collides. Remap only the incoming route references.
        let uniqueProjects = Self.deduplicatingIDs(updatedProjects, id: \.id, key: AppProject.sanitizedID).0
        for var route in payload.tunnelRoutes.map(NestValidation.normalizedTunnelRoute) {
            if let id = route.linkedProjectID, let index = projectIndices[id] {
                route.linkedProjectID = uniqueProjects[index].id
            }
            if let index = updatedRoutes.firstIndex(where: { $0.publicHostname == route.publicHostname }) {
                var replacement = route
                replacement.id = updatedRoutes[index].id
                replacement.createdAt = updatedRoutes[index].createdAt
                updatedRoutes[index] = replacement
            } else {
                updatedRoutes.append(route)
                importedRoutes += 1
            }
        }

        let candidateProjects = uniqueProjects.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        // Check the final set so a batch can swap ports. Refuse the whole import instead
        // of retaining public routes that depended on a project we would have skipped.
        for project in candidateProjects where !appProjects.contains(project) {
            if let issue = ProjectPortChecker.savedIssue(port: project.port, projects: candidateProjects, editingID: project.id)
                ?? NestValidation.commandPortIssue(project) {
                let message = "Could not import \(project.name). \(issue) No records were changed."
                recordPersistenceError(message)
                return MindImportSummary(importedProjects: 0, importedRoutes: 0, warnings: payload.warnings + [message])
            }
        }
        let candidateRoutes = resolvedLinks(
            Self.deduplicatingIDs(updatedRoutes, id: \.id).0,
            sites: sites, projects: candidateProjects
        ).sorted { $0.publicHostname.localizedCaseInsensitiveCompare($1.publicHostname) == .orderedAscending }

        var candidateSettings = settings
        candidateSettings.cloudflareSettings = settings.cloudflareSettings
            .fillingEmptyFields(from: NestValidation.normalizedCloudflareSettings(payload.cloudflareSettings))
        candidateSettings.mindProjectDirectory = payload.sourceDirectory.path
        candidateSettings.hasCompletedMindMigration = true

        let previousProjects = appProjects
        let previousRoutes = tunnelRoutes
        let projectsChanged = candidateProjects != previousProjects
        let routesChanged = candidateRoutes != previousRoutes

        func failed(_ file: StoreFile) -> MindImportSummary {
            // Restore what was already written so disk keeps matching the unchanged lists.
            if file != .projects, projectsChanged { saveEncodable(previousProjects, file: .projects) }
            if file == .settings, routesChanged { saveEncodable(previousRoutes, file: .tunnelRoutes) }
            let reason = saveError(file) ?? "\(file.label) could not be saved."
            return MindImportSummary(importedProjects: 0, importedRoutes: 0,
                                     warnings: payload.warnings + ["Nothing was imported: \(reason)"])
        }

        if projectsChanged, !saveEncodable(candidateProjects, file: .projects) { return failed(.projects) }
        if routesChanged, !saveEncodable(candidateRoutes, file: .tunnelRoutes) { return failed(.tunnelRoutes) }
        guard persistSettings(candidateSettings) else { return failed(.settings) }

        appProjects = candidateProjects
        tunnelRoutes = candidateRoutes

        return MindImportSummary(
            importedProjects: importedProjects,
            importedRoutes: importedRoutes,
            warnings: payload.warnings
        )
    }

    // MARK: - Import / Export

    /// Import sites from legacy export format. Returns the list of imported sites and any validation errors.
    public func importLegacySites(from data: Data) throws -> (imported: [Site], errors: [ImportValidationError]) {
        var entries: [LegacySiteEntry] = []

        // Try v1 format first
        if let export = try? decoder.decode(LegacySiteExport.self, from: data) {
            entries = export.sites
        } else if let array = try? decoder.decode([LegacySiteEntry].self, from: data) {
            entries = array
        } else {
            throw NSError(domain: "Nest", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid import file format."])
        }

        var errors: [ImportValidationError] = []
        var imported: [Site] = []
        let existingDomains = Set(sites.map(\.domain)).union(appProjects.compactMap(\.localDomain))

        for entry in entries {
            let name = entry.name
            if entry.domain.isEmpty {
                errors.append(.missingDomain(siteName: name))
                continue
            }
            if entry.rootPath.isEmpty {
                errors.append(.missingRootPath(siteName: name))
                continue
            }

            let domain = NestValidation.normalizedDomain(entry.domain, defaultTLD: "test")

            if existingDomains.contains(domain) || imported.contains(where: { $0.domain == domain }) {
                errors.append(.duplicateDomain(domain: domain))
                continue
            }

            let rootPath = NestValidation.expandedPath(entry.rootPath)
            let docRoot = Site.inferDocumentRoot(rootPath: rootPath, specified: entry.documentRoot)

            let site = Site(
                name: NestValidation.normalizedName(name),
                domain: domain,
                rootPath: rootPath,
                documentRoot: NestValidation.normalizedRelativePath(docRoot)
            )
            // A site Caddy cannot serve (relative root, `../` document root…) is skipped, like
            // invalid parked folders, so it can never be switched on and block every apply.
            let issues = NestValidation.siteIssues(site)
            guard issues.isEmpty else {
                errors.append(.invalidSite(siteName: name, issues: issues))
                continue
            }
            imported.append(site)
        }

        if !imported.isEmpty {
            guard commitSites(sites + imported) else {
                throw ConfigurationFailure(saveError(.sites) ?? "Could not save the imported sites.")
            }
        }

        return (imported, errors)
    }

    public func exportSites() throws -> Data {
        let export = LegacySiteExport(
            version: 1,
            exportedAt: ISO8601DateFormatter().string(from: Date()),
            sites: sites.map { site in
                LegacySiteEntry(
                    name: site.name,
                    domain: site.domain,
                    rootPath: site.rootPath,
                    documentRoot: site.documentRoot
                )
            }
        )
        return try encoder.encode(export)
    }

    public func importParkedFolderSites(from directory: URL) -> ParkedFolderImportSummary {
        let scan = ParkedFolderScanner.scan(
            directory: directory,
            existingDomains: Set(sites.map(\.domain)).union(appProjects.compactMap(\.localDomain))
        )
        var imported = scan.candidates.map { candidate in
            Site(
                name: candidate.name,
                domain: candidate.domain,
                rootPath: candidate.rootPath,
                documentRoot: candidate.documentRoot
            )
        }

        if !imported.isEmpty {
            // Nothing is imported when the list cannot be saved; `saveError(.sites)` says why.
            if !commitSites(sites + imported) {
                imported = []
            }
        }

        return ParkedFolderImportSummary(
            imported: imported,
            skippedExistingDomains: scan.skippedExisting,
            skippedInvalidFolders: scan.skippedInvalid
        )
    }

    // MARK: - Linking

    /// An explicit link wins while its target exists; otherwise routes link by hostname only.
    /// A shared port is not evidence of identity (many dev servers default to 3000/5173).
    public func reconcileTunnelLinks() {
        let linked = resolvedLinks(tunnelRoutes, sites: sites, projects: appProjects)
        guard linked != tunnelRoutes else { return }
        if readOnly || saveEncodable(linked, file: .tunnelRoutes) { tunnelRoutes = linked }
    }

    /// Links that no longer lead anywhere at launch mean the other file was changed outside Nest.
    /// Unlinking turns those routes off, so keep the version that still has the links.
    private func backUpRoutesBeforeUnlinking() {
        guard !readOnly else { return }
        let linked = resolvedLinks(tunnelRoutes, sites: sites, projects: appProjects)
        let lost = zip(tunnelRoutes, linked).filter { $0.0.active && !$0.1.active }.count
        guard lost > 0 else { return }
        let backupMessage = backupFile(url(for: .tunnelRoutes), suffix: "before-unlinking")
        recordPersistenceError("\(lost) tunnel route(s) pointed to a site or project that is no longer saved and were turned off. \(backupMessage)")
    }

    private func resolvedLinks(_ routes: [TunnelRoute], sites: [Site], projects: [AppProject]) -> [TunnelRoute] {
        guard protectedFiles.isDisjoint(with: [.sites, .projects, .tunnelRoutes]) else { return routes }
        return routes.map { original in
            var route = original
            if route.linkMode == .manual {
                route.linkedSiteDomain = nil
                route.linkedProjectID = nil
            } else if route.kind == .php {
                if let domain = route.linkedSiteDomain {
                    // A file that was missing at launch may be put back; deleting a site unlinks its own routes.
                    if !sites.contains(where: { $0.domain == domain }) { return missingAtLoad.contains(.sites) ? route : route.disconnected() }
                } else if route.linkMode == .automatic {
                    route.linkedSiteDomain = sites.first { $0.domain == route.localDomain }
                        .map(\.domain) ?? sites.first { $0.domain == "\(route.localDomain).test" }?.domain
                } else { return route.disconnected() }
            } else {
                if let id = route.linkedProjectID {
                    if !projects.contains(where: { $0.id == id }) { return missingAtLoad.contains(.projects) ? route : route.disconnected() }
                } else if route.linkMode == .automatic {
                    route.linkedProjectID = projects.first {
                        $0.hostname == route.localDomain || $0.hostname == route.publicHostname
                    }?.id
                } else { return route.disconnected() }
            }
            return route
        }
    }

    private func runOneTimeMindMigrationIfNeeded() {
        guard !settings.hasCompletedMindMigration else { return }
        // Its results could not all be saved (and the completion flag might never persist,
        // re-running the import over the user's edits on every launch).
        let targets: Set<StoreFile> = [.settings, .projects, .tunnelRoutes]
        guard protectedFiles.isDisjoint(with: targets) else { return }
        // The same applies while the Keychain token is unknown (settings cannot be saved, and a
        // token from Mind would replace the unread one) or a target file is already failing to save.
        guard credentialLoaded, credentialError == nil, targets.allSatisfy({ saveErrors[$0] == nil }) else { return }

        guard !settings.mindProjectDirectory.isEmpty else { return }
        let directory = URL(fileURLWithPath: settings.mindProjectDirectory)
        guard FileManager.default.fileExists(atPath: directory.path) else { return }

        let payload: MindImportPayload
        do {
            payload = try MindImportService.buildPayload(from: directory, existingSites: sites, existingRoutes: tunnelRoutes,
                                                         currentSettings: settings)
        } catch {
            recordPersistenceError("Mind migration paused. \(error.localizedDescription) Repair the file and reopen Nest to retry.")
            return
        }

        let hasImportableState =
            !payload.projects.isEmpty
            || !payload.tunnelRoutes.isEmpty
            || payload.cloudflareSettings.hasAPIConfiguration
            || payload.cloudflareSettings.hasLocalConfiguration

        let warnings = hasImportableState ? applyMindImport(payload).warnings : payload.warnings
        warnings.forEach { recordPersistenceError($0) }
    }
}
