import Foundation
import NestLib

@main
struct NestCTL {
    @MainActor
    static func main() async {
        var arguments = Array(CommandLine.arguments.dropFirst())
        // nestctl has no Info.plist, so it must say which app's data it manages before touching
        // storage. The packaged app is the default; NEST_BUNDLE_ID still overrides both.
        let useDevelopmentApp = arguments.contains("--dev")
        arguments.removeAll { $0 == "--dev" }
        AppSettings.bundleIdentifierOverride = useDevelopmentApp
            ? AppSettings.developmentBundleIdentifier
            : AppSettings.productionBundleIdentifier

        let reviewing = AppSettings.reviewDirectory != nil
        if let index = arguments.firstIndex(of: "--review-data") {
            guard reviewing, arguments.indices.contains(index + 1) else {
                fputs("Fixture data requires a debug build and a directory.\n", stderr)
                exit(64)
            }
            arguments.removeSubrange(index...(index + 1))
        }
        guard let command = arguments.first else {
            usage()
            exit(64)
        }

        if ["help", "--help", "-h"].contains(command) { usage(); return }
        if reviewing && !["explain", "render"].contains(command) {
            fputs("Only explain and render are available with fixture data.\n", stderr)
            exit(64)
        }
        if (command == "explain" && arguments.count != 2)
            || (command == "preview-cloudflare" && arguments.count != 1)
            || (command == "push-cloudflare" && arguments.count != 1 &&
                !(arguments.count == 3 && arguments[1] == "--confirm")) {
            usage(to: stderr)
            exit(64)
        }

        // Diagnostics never migrate files. Only Cloudflare preview and push read the token.
        let readOnly = ["explain", "render", "doctor", "preview-cloudflare", "push-cloudflare"].contains(command)
        let store = SiteStore(loadsCredential: false, readOnly: readOnly)
        let target = arguments.dropFirst().first ?? "all"
        let storageError: String?
        switch (command, target) {
        case ("reload", _), ("start", "frankenphp"), ("render", "caddy"):
            storageError = store.caddyConfigurationError
        case ("preview-cloudflare", _), ("push-cloudflare", _),
             ("start", "cloudflared"), ("render", "all"), ("render", "cloudflared"):
            storageError = store.tunnelConfigurationError
        case ("start", "all"):
            storageError = hasTunnel(store) ? store.tunnelConfigurationError : store.caddyConfigurationError
        default:
            storageError = nil
        }
        if let storageError {
            fputs("\(storageError)\n", stderr)
            exit(1)
        }

        do {
            switch command {
            case "start":
                try await start(target, store: store)
            case "stop":
                try await stop(target)
            case "reload":
                try await reload(store: store)
            case "render":
                guard render(target, store: store) else {
                    fputs("Unknown render target: \(target)\n", stderr)
                    usage(to: stderr)
                    exit(2)
                }
            case "doctor":
                let status = await doctor(store: store)
                if status != 0 { exit(status) }
            case "explain":
                let report = try await RouteExplanation.inspect(hostname: target, store: store)
                print(report.text)
            case "preview-cloudflare", "push-cloudflare":
                try await cloudflare(store: store, push: command == "push-cloudflare",
                                     confirmation: arguments.count == 3 ? arguments[2] : nil)
            case "help", "--help", "-h":
                usage()
            default:
                print("Unknown command: \(command)")
                usage()
                exit(64)
            }
        } catch {
            fputs("\(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    private static func usage(to stream: UnsafeMutablePointer<FILE> = stdout) {
        fputs("""
        Usage:
          nestctl [--dev] start [frankenphp|mariadb|cloudflared|all]
          nestctl [--dev] stop [frankenphp|mariadb|cloudflared|all]
          nestctl [--dev] reload
          nestctl [--dev] render [caddy|cloudflared|all]
          nestctl [--dev] doctor
          nestctl [--dev] explain <domain>
          nestctl [--dev] preview-cloudflare
          nestctl [--dev] push-cloudflare [--confirm <preview-id>]

        Manages the installed Nest.app's data. Pass --dev to manage the development build instead.

        """, stream)
    }

    @MainActor
    private static func start(_ target: String, store: SiteStore) async throws {
        switch target {
        case "frankenphp":
            let running = await BlockingWork.run { LocalRedirectProbe.isCaddyAdminReachable() }
            _ = try await ConfigurationService.shared.applyCaddy(settings: store.settings, sites: store.sites, projects: store.appProjects, running: running)
            try runBrew(.start, service: "frankenphp")
        case "mariadb":
            try runBrew(.start, service: "mariadb")
        case "cloudflared":
            try await applyCloudflared(store: store, start: true, push: false)
        case "all":
            try await start("frankenphp", store: store)
            try await start("mariadb", store: store)
            if hasTunnel(store) { try await start("cloudflared", store: store) }
            else { print("Skipped cloudflared: no tunnel is set up in Nest.") }
        default:
            throw CLIError.invalidTarget(target)
        }
    }

    @MainActor
    private static func hasTunnel(_ store: SiteStore) -> Bool {
        store.settings.cloudflareSettings.hasLocalConfiguration
    }

    @MainActor
    private static func stop(_ target: String) async throws {
        switch target {
        case "frankenphp", "mariadb":
            try runBrew(.stop, service: target)
        case "cloudflared":
            // Nest must not start it again on the next site or route edit.
            var state = TunnelState.load()
            state.heldStopped = true
            state.save()
            let result = await Task.detached { LaunchAgentService.stop(label: ProcessController.cloudflaredLaunchAgentLabel) }.value
            guard result.status == 0 else { throw CLIError.requestFailed(result.output) }
        case "all":
            // An unused tunnel isn't one the user stopped.
            let label = ProcessController.cloudflaredLaunchAgentLabel
            let tunnelInUse = await Task.detached { LaunchAgentService.isRunning(label: label) || LaunchAgentService.isInstalled(label: label) }.value
            for service in (tunnelInUse ? ["cloudflared"] : []) + ["frankenphp", "mariadb"] { try await stop(service) }
        default: throw CLIError.invalidTarget(target)
        }
        print("Stopped managed service: \(target). Externally managed processes are left running.")
    }

    /// Reloading needs Caddy's admin API; with FrankenPHP stopped, save the config like the app does
    /// ("Saved • FrankenPHP stopped") instead of failing the reload and rolling back.
    @MainActor
    private static func reload(store: SiteStore) async throws {
        let running = await BlockingWork.run { LocalRedirectProbe.isCaddyAdminReachable() }
        let message = try await ConfigurationService.shared.applyCaddy(settings: store.settings, sites: store.sites, projects: store.appProjects, running: running)
        print(message)
    }

    /// Returns false for an unknown target, after printing nothing.
    @MainActor
    private static func render(_ target: String, store: SiteStore) -> Bool {
        switch target {
        case "caddy":
            print(caddyRenderer(store: store).render(sites: store.sites, projects: store.appProjects))
        case "cloudflared":
            print(tunnelRenderer(store: store).render(routes: store.tunnelRoutes, sites: store.sites, projects: store.appProjects))
        case "all":
            print("# Caddyfile")
            print(caddyRenderer(store: store).render(sites: store.sites, projects: store.appProjects))
            print("\n# cloudflared")
            print(tunnelRenderer(store: store).render(routes: store.tunnelRoutes, sites: store.sites, projects: store.appProjects))
        default:
            return false
        }
        return true
    }

    /// Prints every check and returns the exit status: 1 when any `[error]` line was printed.
    @MainActor
    private static func doctor(store: SiteStore) async -> Int32 {
        print("[info] Data: \(AppSettings.nestDataDirectory)")
        let runtimeIssues = store.settings.runtimePaths.validate()
        if runtimeIssues.isEmpty {
            print("[ok] Runtime paths")
        } else {
            for issue in runtimeIssues {
                print("[error] \(issue)")
            }
        }
        for issue in store.settings.runtimePaths.optionalIssues() {
            print("[warning] \(issue)")
        }

        let storageError = store.tunnelConfigurationError
        if let storageError { print("[error] \(storageError)") }
        for error in store.persistenceErrors {
            print("[warning] \(error)")
        }

        // SMAppService cannot see the helper from outside Nest.app; ask launchd and the system instead.
        let checks = await BlockingWork.run(qos: .userInitiated) {
            PrerequisiteChecker.checkAll(pfHelperStatus: PFHelperManager.statusFromSystem())
        }
        for check in checks {
            let status = check.passed ? "ok" : check.severity.rawValue
            print("[\(status)] \(check.name): \(check.detail)")
            for command in check.fixCommands {
                print("  fix: \(command)")
            }
        }
        if storageError != nil { return 1 }
        return PrerequisiteChecker.doctorExitStatus(runtimeIssues: runtimeIssues, checks: checks)
    }

    @MainActor
    private static func cloudflare(store: SiteStore, push: Bool, confirmation: String?) async throws {
        store.loadCredentialIfNeeded()
        if let error = store.credentialError ?? store.tunnelConfigurationError {
            throw CLIError.requestFailed(error)
        }
        let preview = try await CloudflareService.previewTunnel(settings: store.settings.cloudflareSettings,
            routes: store.tunnelRoutes, sites: store.sites, projects: store.appProjects)
        print(preview.summary)
        print("Preview ID  \(preview.confirmationID)")
        guard push else { return }
        if let confirmation, confirmation != preview.confirmationID {
            throw CLIError.requestFailed("The preview has changed. Review the current changes and confirm the new preview ID.")
        }
        if preview.requiresConfirmation && confirmation == nil {
            throw CLIError.requestFailed("Review these changes before running push-cloudflare --confirm \(preview.confirmationID).")
        }
        try await applyCloudflared(store: store, start: false, push: true, preview: preview)
    }

    @MainActor
    private static func applyCloudflared(store: SiteStore, start: Bool, push: Bool,
                                        preview: TunnelSyncPreview? = nil) async throws {
        let settings = store.settings
        let running = await Task.detached { LaunchAgentService.isRunning(label: ProcessController.cloudflaredLaunchAgentLabel) }.value
        let message = try await ConfigurationService.shared.applyTunnel(settings: settings, routes: store.tunnelRoutes,
            sites: store.sites, projects: store.appProjects, running: start || running, push: push,
            approvedPreview: preview)
        var state = TunnelState.load()
        if start { state.heldStopped = false }
        // The token isn't loaded for a plain start, so ask whether there is anything to publish to.
        let cloudflare = settings.cloudflareSettings
        if push || cloudflare.accountId.isEmpty || cloudflare.zoneId.isEmpty || cloudflare.tunnelId.isEmpty {
            state.publishedDigest = TunnelState.digest(settings: settings.cloudflareSettings, routes: store.tunnelRoutes,
                                                       sites: store.sites, projects: store.appProjects)
        }
        state.save()
        print(message)
    }

    @MainActor
    private static func caddyRenderer(store: SiteStore) -> ConfigRenderer {
        ConfigRenderer(
            configDirectory: store.settings.caddyConfigDirectory,
            frankenphpLogPath: store.settings.runtimePaths.frankenphpLog
        )
    }

    @MainActor
    private static func tunnelRenderer(store: SiteStore) -> TunnelConfigRenderer {
        TunnelConfigRenderer(settings: store.settings.cloudflareSettings)
    }

    private static func runBrew(_ action: BrewServiceAction, service: String) throws {
        guard FileManager.default.isExecutableFile(atPath: BrewServiceController.brewPath) else {
            throw CLIError.requestFailed("Homebrew is not available at \(BrewServiceController.brewPath).")
        }
        let result = SystemProcess.capture(
            BrewServiceController.brewPath,
            arguments: ["services", action.rawValue, service], timeout: 120
        )
        guard result.status == 0 else {
            throw CLIError.requestFailed(result.output.isEmpty ? "brew services \(action.rawValue) \(service) failed." : result.output)
        }
        print("\(action.rawValue.capitalized)ed \(service).")
    }

    private enum CLIError: LocalizedError {
        case invalidTarget(String)
        case requestFailed(String)

        var errorDescription: String? {
            switch self {
            case .invalidTarget(let target):
                return "Invalid target: \(target)"
            case .requestFailed(let message):
                return message
            }
        }
    }
}
