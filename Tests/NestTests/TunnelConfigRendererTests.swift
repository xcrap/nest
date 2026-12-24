import Foundation
import NestLib

enum TunnelConfigRendererTests {
    static func runAll() -> (passed: Int, failed: Int) {
        var passed = 0
        var failed = 0

        func assert(_ condition: Bool, _ msg: String, file: String = #file, line: Int = #line) {
            if condition {
                passed += 1
            } else {
                failed += 1
                print("  FAIL: \(msg) (\(file):\(line))")
            }
        }

        let settings = CloudflareSettings(
            tunnelName: "local-testing",
            tunnelDomain: "abc.cfargotunnel.com",
            configPath: "/tmp/cloudflared/config.yaml",
            credentialsFilePath: "/Users/test/.cloudflared/abc.json"
        )
        let renderer = TunnelConfigRenderer(settings: settings)

        // Test: resolves linked PHP and app routes using current Nest state.
        do {
            let sites = [
                Site(name: "Alza", domain: "alza.test", rootPath: "/Users/test/alza", status: .running)
            ]
            let projects = [
                AppProject(name: "Azo", hostname: "azo.waka.pt", directory: "/Users/test/azo", port: 3999)
            ]
            let routes = [
                TunnelRoute(kind: .php, subdomain: "alza", publicDomain: "waka.pt", localDomain: "legacy.test", originPort: 443, linkedSiteDomain: "alza.test"),
                TunnelRoute(kind: .app, subdomain: "azo", publicDomain: "waka.pt", localDomain: "old.waka.pt", originPort: 3000, linkedProjectID: projects[0].id)
            ]

            let resolved = renderer.resolvedRoutes(routes: routes, sites: sites, projects: projects)
            assert(resolved.count == 2, "should resolve both supported routes")
            assert(resolved.contains { $0.hostname == "alza.waka.pt" && $0.httpHostHeader == "alza.test" && $0.service == "https://localhost:443" }, "should resolve linked php site")
            assert(resolved.contains { $0.hostname == "azo.waka.pt" && $0.httpHostHeader == "azo.waka.pt" && $0.service == "http://localhost:3999" }, "should resolve linked app project")
        }

        // Test: render includes fallback and credentials metadata.
        do {
            let content = renderer.render(routes: [], sites: [], projects: [])
            assert(content.contains("tunnel: local-testing"), "should include tunnel name")
            assert(content.contains("credentials-file: /Users/test/.cloudflared/abc.json"), "should include credentials file")
            assert(content.contains("protocol: http2"), "should use HTTP/2 when QUIC is unavailable")
            assert(content.contains("http_status:404"), "should include fallback service")
        }

        // Test: the active launch-agent label cannot also be considered legacy.
        do {
            assert(
                !ProcessController.legacyCloudflaredLaunchAgentLabels.contains(ProcessController.cloudflaredLaunchAgentLabel),
                "current cloudflared launch agent should not be removed as legacy"
            )
            assert(
                ProcessController.legacyCloudflaredLaunchAgentLabels.contains("app.nest.cloudflared"),
                "should recognize the pre-namespaced cloudflared launch agent"
            )
        }

        // Test: quotes YAML scalars that need escaping.
        do {
            let quotedRenderer = TunnelConfigRenderer(
                settings: CloudflareSettings(
                    tunnelName: "local testing",
                    tunnelDomain: "abc.cfargotunnel.com",
                    configPath: "/tmp/cloudflared/config.yaml",
                    credentialsFilePath: "/Users/test/Cloudflare Files/abc.json"
                )
            )
            let content = quotedRenderer.render(routes: [], sites: [], projects: [])
            assert(content.contains("tunnel: \"local testing\""), "should quote tunnel names with spaces")
            assert(content.contains("credentials-file: \"/Users/test/Cloudflare Files/abc.json\""), "should quote paths with spaces")
        }

        // Auto Detect must round trip the same metadata the renderer writes.
        do {
            let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: home) }
            let folder = home.appendingPathComponent(".cloudflared")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let config = folder.appendingPathComponent("config.yml")
            let original = CloudflareSettings(
                tunnelName: #"Local Server "QA" \ tunnel: #1"#,
                configPath: config.path,
                credentialsFilePath: #"/tmp/Local Server "QA" \ Files/abc.json"#
            )
            let document = TunnelConfigRenderer(settings: original).render(routes: [], sites: [], projects: [])
            try document.write(to: config, atomically: true, encoding: .utf8)
            let detected = CloudflareSettings.detectDefaults(homeDirectory: home.path)
            assert(detected.tunnelName == original.tunnelName, "Auto Detect restores quotes and backslashes in a name")
            assert(detected.credentialsFilePath == original.credentialsFilePath && detected.tunnelId == "abc",
                   "Auto Detect restores the credentials path before extracting the ID")
            assert(TunnelConfigRenderer(settings: detected).render(routes: [], sites: [], projects: []) == document,
                   "re-rendering detected YAML does not add another layer of quotes")

            try """
            tunnel: 'Owner''s #1' # inline comment
            credentials-file: "/tmp/Cloud Files/abc.json" # path
            """.write(to: config, atomically: true, encoding: .utf8)
            let commented = CloudflareSettings.detectDefaults(homeDirectory: home.path)
            assert(commented.tunnelName == "Owner's #1" && commented.credentialsFilePath == "/tmp/Cloud Files/abc.json",
                   "Auto Detect handles comments outside single and double quotes")
            try Data("{}".utf8).write(to: folder.appendingPathComponent("unrelated.json"))
            try "tunnel: other\ncredentials-file: \"missing closing quote\n".write(to: config, atomically: true, encoding: .utf8)
            let malformed = CloudflareSettings.detectDefaults(homeDirectory: home.path)
            assert(detected.mergingDetected(malformed) == detected, "malformed YAML cannot switch Auto Detect to an unrelated tunnel")
            try "tunnel: example\n".write(to: config, atomically: true, encoding: .utf8)
            assert(CloudflareSettings.detectDefaults(homeDirectory: home.path).tunnelId == "unrelated",
                   "one credential remains discoverable when the key is absent")
            try Data("{}".utf8).write(to: folder.appendingPathComponent("another.json"))
            assert(CloudflareSettings.detectDefaults(homeDirectory: home.path).tunnelId.isEmpty,
                   "Auto Detect does not guess among multiple credential files")
        } catch {
            assert(false, "Auto Detect fixture failed: \(error)")
        }

        // Test: an enabled route to a turned-off site is reported, whatever the reachability check says.
        do {
            func site(_ name: String, _ status: SiteStatus) -> Site { Site(name: name, domain: "shop.test", rootPath: "/work/\(name)", status: status) }
            func route(active: Bool = true, mode: TunnelLinkMode = .automatic, kind: TunnelRouteKind = .php) -> TunnelRoute {
                TunnelRoute(kind: kind, subdomain: "shop", publicDomain: "example.org", localDomain: "shop.test", originPort: 443,
                            active: active, linkedSiteDomain: mode == .manual ? nil : "shop.test", linkMode: mode)
            }
            func off(_ route: TunnelRoute, _ sites: [Site], projects: [AppProject] = [], unserved: Set<String> = ["shop.test"]) -> String? {
                renderer.turnedOffSite(for: route, sites: sites, projects: projects, unserved: unserved)?.name
            }
            assert(off(route(), [site("Shop", .stopped)], unserved: []) == nil, "a site Caddy serves from an override is not called off")
            var direct = route()
            direct.originPort = 9000
            assert(off(direct, [site("Shop", .stopped)]) == nil, "an origin on another port doesn't go through FrankenPHP")
            assert(off(route(), [site("Shop", .stopped)]) == "Shop", "a linked site that is off is named")
            assert(off(route(mode: .manual), [site("Shop", .stopped)]) == "Shop", "a manual route to the same domain is covered")
            assert(off(route(), [site("Shop", .running)]) == nil, "a site that is on is fine")
            assert(off(route(), [site("Old", .stopped), site("Shop", .running)]) == nil, "another running site can serve the domain")
            assert(off(route(active: false), [site("Shop", .stopped)]) == nil, "a disabled route has no visitors")
            assert(off(route(kind: .app), [site("Shop", .stopped)]) == nil, "a project route does not depend on a site")
            assert(off(route(), []) == nil, "an unknown domain is not called turned off")
            let project = AppProject(name: "Shop app", hostname: "app.example.org", directory: "/work/app", port: 5173, localDomain: "shop.test")
            assert(off(route(mode: .manual), [site("Shop", .stopped)], projects: [project]) == nil, "a project can serve the domain")
        }

        // Test: validation rejects unresolved active routes.
        do {
            let routes = [
                TunnelRoute(kind: .app, subdomain: "bad route", publicDomain: "waka.pt", localDomain: "", originPort: 0),
            ]
            let issues = renderer.validationIssues(routes: routes, sites: [], projects: [])
            assert(issues.contains { $0.contains("valid DNS label") }, "should validate route hostnames")
            assert(issues.contains { $0.contains("no resolvable local origin") }, "should reject unresolved routes")
        }

        return (passed, failed)
    }
}
