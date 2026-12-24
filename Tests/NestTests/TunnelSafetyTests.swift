import Foundation
import NestLib

/// Taking over an existing cloudflared config, staying stopped, and starting without Cloudflare.
enum TunnelSafetyTests {
    @MainActor
    static func runAll() async -> (passed: Int, failed: Int) {
        var passed = 0, failed = 0
        func check(_ condition: Bool, _ message: String) {
            if condition { passed += 1 } else { failed += 1; print("    FAIL: \(message)") }
        }
        func waitFor(_ condition: () -> Bool) async {
            for _ in 0..<400 { if condition() { return }; try? await Task.sleep(for: .milliseconds(5)) }
        }

        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("nest-tunnel-safety-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let route = TunnelRoute(id: "shop", kind: .php, subdomain: "shop", publicDomain: "example.org", localDomain: "shop.test", originPort: 443, active: true)

        // A config Nest didn't write
        do {
            let folder = root.appendingPathComponent("cloudflared")
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let path = folder.appendingPathComponent("config.yml").path
            var settings = AppSettings()
            settings.cloudflareSettings = CloudflareSettings(tunnelName: "nest", configPath: path, credentialsFilePath: "/tmp/fixture.json")
            let service = ConfigurationService(command: { _, _ in CommandResult(status: 0, output: "") }, reload: { _ in })
            func apply(_ routes: [TunnelRoute]) async throws {
                _ = try await service.applyTunnel(settings: settings, routes: routes, sites: [], projects: [], running: false, push: false)
            }
            func read() -> String { (try? String(contentsOfFile: path, encoding: .utf8)) ?? "" }
            func conflict(_ routes: [TunnelRoute]) async -> ExistingTunnelConfiguration? {
                do { try await apply(routes); return nil } catch { return error as? ExistingTunnelConfiguration }
            }

            let foreign = """
            tunnel: "other" # mine
            credentials-file: /private/secret.json
            warp-routing:
              enabled: true
            ingress:
              # - hostname: commented.example.org
              - hostname: "crm.example.org"
                service: http://localhost:9000
              - hostname: shop.example.org
                path: /api
                service: http://localhost:9001
              - service: http://localhost:80
            """
            try foreign.write(toFile: path, atomically: true, encoding: .utf8)
            let found = await conflict([route])
            check(found?.hostnames == ["crm.example.org"], "hostnames without a Nest route are listed, comments are not")
            check(found?.usesAnotherTunnel == true, "a different tunnel is reported")
            check(found?.otherSettings == ["warp-routing", "path rules", "a catch-all rule"], "other settings are named")
            check(found?.localizedDescription.contains("secret.json") == false && found?.localizedDescription.contains("9000") == false, "values stay out of the message")
            check(read() == foreign, "the existing file is untouched until the user agrees")

            if let found { await service.approveReplacement(of: found) }
            try (foreign + "\n# changed").write(toFile: path, atomically: true, encoding: .utf8)
            let changed = await conflict([route])
            check(changed != nil, "agreeing covers only the content that was shown")
            if let changed { await service.approveReplacement(of: changed) }
            try await apply([route])
            check(read().contains("shop.example.org") && !read().contains("crm.example.org"), "an agreed replacement is written")
            check((try? String(contentsOfFile: ConfigurationService.firstBackupPath(for: path), encoding: .utf8)) == foreign + "\n# changed", "the replaced file is kept")
            let mode = (try? fm.attributesOfItem(atPath: ConfigurationService.firstBackupPath(for: path))[.posixPermissions]) as? Int
            check(mode == 0o600, "backups are private to this account")

            try await apply([])
            check(!read().contains("shop.example.org"), "removing a route from Nest's own file needs no question")
            try await apply([route])
            try read().replacingOccurrences(of: "  - service: http_status:404", with: "  - hostname: added.example.org\n    service: http://localhost:1\n  - service: http_status:404")
                .write(toFile: path, atomically: true, encoding: .utf8)
            let byHand = read()
            let added = await conflict([route])
            check(added?.hostnames == ["added.example.org"], "a hostname added by hand to Nest's file is noticed")
            if let added { await service.approveReplacement(of: added) }
            for routes in [[route], [], [route]] { try await apply(routes) }
            let copy = ConfigurationService.editedCopyPath(for: path, content: Data(byHand.utf8))
            check((try? String(contentsOfFile: copy, encoding: .utf8)) == byHand, "the replaced file outlives later changes")

            // Files from versions that kept no record of their output
            let renderer = TunnelConfigRenderer(settings: settings.cloudflareSettings)
            let generated = renderer.render(routes: [route], sites: [], projects: [])
            check(TunnelConfigRenderer.isGenerated(generated), "Nest recognizes its own output")
            check(TunnelConfigRenderer.isGenerated(renderer.render(routes: [], sites: [], projects: [])), "an empty route list is recognized")
            check(TunnelConfigRenderer.isGenerated(generated.replacingOccurrences(of: "protocol: http2\n", with: "")), "output from before the protocol setting is recognized")
            check(!TunnelConfigRenderer.isGenerated(foreign), "a hand-written file is not")
            let old = folder.appendingPathComponent("old/config.yml").path
            try fm.createDirectory(atPath: (old as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            settings.cloudflareSettings.configPath = old
            try generated.write(toFile: old, atomically: true, encoding: .utf8)
            check(await conflict([]) == nil, "an older Nest file is updated without a question")

            let starter = folder.appendingPathComponent("starter/config.yml").path
            try fm.createDirectory(atPath: (starter as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            settings.cloudflareSettings.configPath = starter
            try "tunnel: nest\ncredentials-file: /tmp/a.json\ningress:\n- service: http_status:404\n".write(toFile: starter, atomically: true, encoding: .utf8)
            check(await conflict([route]) == nil, "a file that loses nothing is replaced without a question")

            for (index, rules) in ["ingress:\n  - {hostname: a.example.org, service: http://localhost:1}\n", "ingress: [{service: http://localhost:1}]\n"].enumerated() {
                let inline = folder.appendingPathComponent("inline\(index)/config.yml").path
                try fm.createDirectory(atPath: (inline as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
                settings.cloudflareSettings.configPath = inline
                try ("tunnel: nest\n" + rules).write(toFile: inline, atomically: true, encoding: .utf8)
                check(await conflict([route])?.otherSettings == ["inline rules"], "rules on one line are asked about too: \(index)")
            }
        } catch { check(false, "existing config fixture failed: \(error)") }

        var local = AppSettings()
        local.cloudflareSettings = CloudflareSettings(tunnelName: "t", configPath: "/tmp/c.yml", credentialsFilePath: "/tmp/c.json")
        var api = local
        api.cloudflareSettings.apiToken = "fixture"
        api.cloudflareSettings.zoneId = "zone"
        api.cloudflareSettings.accountId = "account"
        api.cloudflareSettings.tunnelId = "tunnel"
        api.cloudflareSettings.tunnelDomain = "tunnel.example.net"

        // The conflict reaches the user, and both answers work.
        do {
            guard let existing = await sampleConflict(in: root) else { return (passed, failed + 1) }
            var calls = 0
            let controller = ProcessController(applyTunnel: { _, _, _, _, _, _ in
                calls += 1
                if calls < 3 { throw existing }
                return "Applied"
            }, probeRoute: { _ in .reachable(200) }, hooks: ProcessControllerTests.inertHooks())
            controller.applyTunnels(settings: local, routes: [route], sites: [], projects: [], push: false, start: true)
            await waitFor { controller.tunnelConflict != nil && !controller.isServiceBusy("Cloudflared") }
            check(controller.tunnelApplyState == .pending && !controller.cloudflaredRunning, "nothing runs while the question is open")
            if let conflict = controller.tunnelConflict { controller.cancelTunnelConflict(conflict.id) }
            if case .failed(let reason) = controller.tunnelApplyState { check(reason.contains("Nothing was changed"), "cancelling explains what to do") }
            else { check(false, "cancelling explains what to do") }
            controller.applyTunnels(settings: local, routes: [route], sites: [], projects: [], push: false, start: true)
            await waitFor { controller.tunnelConflict != nil && !controller.isServiceBusy("Cloudflared") }
            if let conflict = controller.tunnelConflict { controller.replaceExistingTunnelConfiguration(conflict.id) }
            await waitFor { controller.cloudflaredRunning }
            check(calls == 3 && controller.tunnelConflict == nil, "replacing retries the same request")
        }

        // Start, with Cloudflare refusing the token
        do {
            var calls: [String] = []
            let controller = ProcessController(applyTunnel: { _, _, _, _, running, push in
                calls.append("\(running):\(push)"); return "Applied"
            }, previewTunnel: { _, _, _, _ in throw ConfigurationFailure("Invalid API token") },
               probeRoute: { _ in .reachable(200) }, hooks: ProcessControllerTests.inertHooks())
            controller.startCloudflared(settings: api, routes: [route], sites: [], projects: [])
            await waitFor { controller.cloudflaredError != nil && !controller.isServiceBusy("Cloudflared") }
            check(calls == ["true:false"] && controller.cloudflaredRunning, "the connector starts from the local file")
            check(controller.cloudflaredError == "Invalid API token", "the Cloudflare problem is still reported")
        }
        do {
            var calls: [String] = []
            let controller = ProcessController(applyTunnel: { _, _, _, _, running, push in
                calls.append("\(running):\(push)"); return "Applied"
            }, probeRoute: { _ in .reachable(200) }, hooks: ProcessControllerTests.inertHooks())
            controller.startCloudflared(settings: api, routes: [route], sites: [], projects: [])
            await waitFor { calls.count == 2 && !controller.isServiceBusy("Cloudflared") }
            check(calls == ["true:false", "false:true"], "publishing follows without a second restart")
            check(controller.cloudflaredRunning && controller.tunnelApplyState == .applied("Published • DNS and routes synced"), "a normal start ends published and running")
        }

        // Stop survives later edits and a relaunch; only Start ends it.
        do {
            var saved = TunnelState()
            var runs: [Bool] = []
            var hooks = ProcessControllerTests.inertHooks()
            hooks.tunnelState = ({ saved }, { saved = $0 })
            func controller() -> ProcessController {
                ProcessController(applyTunnel: { _, _, _, _, running, _ in runs.append(running); return "Applied" },
                                  probeRoute: { _ in .reachable(200) }, hooks: hooks)
            }
            let first = controller()
            first.markTunnelsPending(settings: api, routes: [route], sites: [], projects: [], automaticallyApply: true)
            await waitFor { runs.count == 1 && !first.isServiceBusy("Cloudflared") }
            check(runs == [true], "the first active route starts the connector")
            await waitFor { first.routeHealth["shop"] == .reachable(200) }
            first.stopCloudflared()
            await waitFor { !first.cloudflaredRunning && !first.isServiceBusy("Cloudflared") }
            check(saved.heldStopped && first.routeHealth.isEmpty, "stopping is remembered and clears old reachability")
            var edited = route
            edited.subdomain = "store"
            first.markTunnelsPending(settings: api, routes: [edited], sites: [], projects: [], automaticallyApply: true)
            await waitFor { runs.count == 2 && !first.isServiceBusy("Cloudflared") }
            check(runs == [true, false] && first.tunnelApplyState == .applied("Published • connector stopped"), "an edit publishes without restarting")
            check(first.routeHealth.isEmpty, "a stopped tunnel is not checked")
            check(!first.hasUnpublishedRoutes, "published routes are current")

            // Stopped by nestctl while the window was hidden: the last known status still says running.
            var elsewhere = ProcessControllerTests.inertHooks()
            var other = TunnelState()
            elsewhere.tunnelState = ({ other }, { other = $0 })
            var restarts: [Bool] = []
            let stale = ProcessController(applyTunnel: { _, _, _, _, running, _ in restarts.append(running); return "Applied" },
                                          probeRoute: { _ in .reachable(200) }, hooks: elsewhere)
            stale.startCloudflared(settings: local, routes: [route], sites: [], projects: [])
            await waitFor { stale.cloudflaredRunning && !stale.isServiceBusy("Cloudflared") }
            other.heldStopped = true
            let before = restarts.count
            stale.markTunnelsPending(settings: local, routes: [edited], sites: [], projects: [], automaticallyApply: true)
            await waitFor { restarts.count > before && !stale.isServiceBusy("Cloudflared") }
            check(before == 1 && restarts.dropFirst(before).allSatisfy { !$0 } && restarts.count > before && !stale.cloudflaredRunning, "a tunnel stopped elsewhere isn't restarted by an edit")

            // A linked project that can't be found
            var linked = route
            linked.kind = .app
            linked.linkedProjectID = "gone"
            linked.originPort = 3000
            let renderer = TunnelConfigRenderer(settings: local.cloudflareSettings)
            check(renderer.destination(for: linked, sites: [], projects: []) == nil, "a route never falls back to a missing project's old port")
            check(!renderer.validationIssues(routes: [linked], sites: [], projects: []).isEmpty, "and the change is held back")

            let second = controller()
            second.markTunnelsPending(settings: api, routes: [route], sites: [], projects: [])
            check(second.hasUnpublishedRoutes, "after a relaunch, unpublished changes are still known")
            second.startCloudflared(settings: api, routes: [route], sites: [], projects: [])
            await waitFor { second.cloudflaredRunning && !second.isServiceBusy("Cloudflared") }
            check(!saved.heldStopped && !second.hasUnpublishedRoutes, "Start lets later edits run the connector again")
            check(saved.publishedDigest?.contains("fixture") == false, "the saved state holds no token")
        }

        // Turned-off sites and what Caddy really serves
        do {
            func servers(_ routes: String, listen: String = ":8443") -> Data { Data(#"{"srv0":{"listen":["\#(listen)"],"routes":[\#(routes)]}}"#.utf8) }
            let host = #"{"match":[{"host":["on.test"]}],"handle":[{"handler":"static_response"}]}"#
            let open = #"{"handle":[{"handler":"static_response"}]}"#
            let domains: Set<String> = ["on.test", "off.test"]
            check(RouteExplanation.unservedDomains(domains, servers: servers(host)) == ["off.test"], "an override's domain counts as served")
            check(RouteExplanation.unservedDomains(domains, servers: servers(host + "," + open)).isEmpty, "a rule without a host serves every domain")
            check(RouteExplanation.unservedDomains(["off.test"], servers: servers(open, listen: ":9000")) == ["off.test"], "a rule on another port doesn't")
            check(RouteExplanation.unservedDomains(domains, servers: nil).isEmpty, "no answer from Caddy claims nothing")

            let off = Site(name: "Shop", domain: "shop.test", rootPath: "/work/shop", status: .stopped)
            let on = Site(name: "New shop", domain: "shop.test", rootPath: "/work/new", status: .running)
            func explain(_ sites: [Site], _ route: TunnelRoute, _ servers: Data?) -> String {
                RouteExplanation(hostname: "shop.example.org", sites: sites, projects: [], routes: [route],
                                 observation: .init(servers: servers, overrides: [:]) { _ in [:] }).text
            }
            let served = Data(String(decoding: servers(host), as: UTF8.self).replacingOccurrences(of: "on.test", with: "shop.test").utf8)
            check(!explain([off], route, served).contains("blank page"), "a site served by an override isn't called off")
            check(explain([off], route, servers(host)).contains("blank page"), "a site nothing serves is")
            check(explain([off, on], route, served).contains("New shop"), "the enabled site is preferred for a shared domain")
            var direct = route
            direct.originPort = 9000
            check(!explain([off], direct, servers(host)).contains("blank page"), "an origin on another port doesn't depend on the site")
        }

        // Redirects that only work here
        do {
            func health(_ status: Int, _ location: String) async -> RouteHealth {
                await RouteHealthService { request in
                    (Data(), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Location": location])!)
                }.check(hostname: "shop.example.org")
            }
            check(await health(301, "https://shop.test/") == .localRedirect("shop.test"), "a redirect to a .test site is a problem")
            check(await health(302, "http://localhost:8080/login") == .localRedirect("localhost"), "a redirect to localhost is too")
            check(await health(301, "https://www.example.org/") == .reachable(301), "a redirect to another public site is fine")
        }
        return (passed, failed)
    }

    private static func sampleConflict(in root: URL) async -> ExistingTunnelConfiguration? {
        let path = root.appendingPathComponent("sample/config.yml")
        try? FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? "tunnel: t\ningress:\n  - hostname: mine.example.org\n    service: http://localhost:1\n".write(to: path, atomically: true, encoding: .utf8)
        var settings = AppSettings()
        settings.cloudflareSettings = CloudflareSettings(tunnelName: "t", configPath: path.path, credentialsFilePath: "/tmp/c.json")
        let service = ConfigurationService(command: { _, _ in CommandResult(status: 0, output: "") }, reload: { _ in })
        do { _ = try await service.applyTunnel(settings: settings, routes: [], sites: [], projects: [], running: false, push: false) }
        catch { return error as? ExistingTunnelConfiguration }
        return nil
    }
}
