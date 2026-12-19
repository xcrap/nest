import Foundation
import NestLib

enum MindImportServiceTests {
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

        // Test: parses supported live cloudflared config entries.
        do {
            let config = """
            tunnel: local-testing
            credentials-file: /Users/test/.cloudflared/abc.json

            ingress:
              - hostname: alza.waka.pt
                service: https://localhost:443
                originRequest:
                  noTLSVerify: true
                  httpHostHeader: alza.test

              - hostname: azo.waka.pt
                service: http://localhost:3999
                originRequest:
                  httpHostHeader: azo.waka.pt

              - hostname: ssh.waka.pt
                service: ssh://localhost:22

              - service: http_status:404
            """

            let snapshot = MindImportService.parseConfigString(config, configPath: "/tmp/config.yaml")
            assert(snapshot.tunnelName == "local-testing", "should parse tunnel name")
            assert(snapshot.credentialsFilePath == "/Users/test/.cloudflared/abc.json", "should parse credentials path")
            assert(snapshot.routes.count == 2, "should parse supported routes only")
            assert(snapshot.routes.contains { $0.publicHostname == "alza.waka.pt" && $0.kind == .php && $0.localDomain == "alza.test" }, "should parse php route")
            assert(snapshot.routes.contains { $0.publicHostname == "azo.waka.pt" && $0.kind == .app && $0.originPort == 3999 }, "should parse app route")
            assert(snapshot.warnings.count == 1, "should warn about unsupported custom routes")
        }

        // A path, an unsupported option or an unsupported origin cannot become an active hostname.
        do {
            let config = """
            tunnel: "Local Server"
            credentials-file: '/tmp/Local Server.json' # test
            ingress:
              - hostname: "app.example.com"
                path: ^/api
                service: http://localhost:3000
              - hostname: guarded.example.com
                service: http://localhost:3001
                originRequest:
                  access:
                    required: true
              - hostname: invalid.example.com
                service: http://localhost:3002/admin
              - service: http://localhost:3003
                hostname: clean.example.com
              - service: http_status:404
            """
            let snapshot = MindImportService.parseConfigString(config, configPath: "/tmp/config.yml")
            assert(snapshot.tunnelName == "Local Server" && snapshot.credentialsFilePath == "/tmp/Local Server.json",
                   "Mind decodes quoted values using the same scalar rules as detection")
            assert(snapshot.routes.filter(\.active).map(\.publicHostname) == ["clean.example.com"], "only the unrestricted hostname is active")
            assert(snapshot.routes.first { $0.publicHostname == "app.example.com" }?.active == false, "a single path rule is disabled")
            assert(snapshot.routes.first { $0.publicHostname == "clean.example.com" }?.localDomain == "clean.example.com",
                   "an omitted Host override forwards the original public hostname")
            assert(snapshot.warnings.count == 3, "the restricted and unsupported origins each produce a warning")
        }

        // Repeated ingress rules must stay disabled even when Mind has its own enabled route.
        do {
            let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("nest-mind-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let configPath = directory.appendingPathComponent("config.yml").path
            try """
            tunnel: t
            credentials-file: /tmp/t.json
            ingress:
              - hostname: app.example.com
                path: /api
                service: http://localhost:3000
                originRequest:
                  httpHostHeader: app.example.com
              - hostname: app.example.com
                service: http://localhost:3001
                originRequest:
                  httpHostHeader: app.example.com
              - service: http_status:404
            """.write(toFile: configPath, atomically: true, encoding: .utf8)
            let data = directory.appendingPathComponent("data")
            try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
            let mindRoute = #"{"sites":[{"kind":"app","subdomain":"APP","publicDomain":"example.com","localDomain":"app.example.com","port":3000,"active":true}]}"#
            try Data(mindRoute.utf8).write(to: data.appendingPathComponent("sites.json"))
            var settings = AppSettings()
            settings.cloudflareSettings.configPath = configPath
            let payload = try MindImportService.buildPayload(from: directory, existingSites: [], currentSettings: settings)
            assert(payload.tunnelRoutes.count == 1 && payload.tunnelRoutes.first?.active == false, "duplicate hostname groups stay disabled after merging Mind")
            let rendered = TunnelConfigRenderer(settings: payload.cloudflareSettings).render(routes: payload.tunnelRoutes, sites: [], projects: [])
            assert(!rendered.contains("localhost:300"), "neither restricted origin can be published by the local connector")
            assert(payload.warnings.contains { $0.contains("several cloudflared ingress rules") }, "should warn about repeated hostnames")
        } catch {
            failed += 1
            print("  FAIL: duplicate hostname import threw: \(error)")
        }

        // Optional source files must be absent or valid. A directory cannot be mistaken for a missing file.
        do {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("nest-mind-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }
            let data = directory.appendingPathComponent("data")
            try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
            let settings = AppSettings(cloudflareSettings: .init(configPath: directory.appendingPathComponent("missing.yml").path))
            for name in ["sites.json", "cloudflare.json", "projects.json"] {
                let url = data.appendingPathComponent(name)
                if name == "projects.json" { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
                else { try Data("{}".utf8).write(to: url) }
                do {
                    _ = try MindImportService.buildPayload(from: directory, existingSites: [], currentSettings: settings)
                    assert(false, "unreadable \(name) must fail the import")
                } catch {
                    assert(error.localizedDescription.contains(name), "the import error identifies \(name)")
                }
                try FileManager.default.removeItem(at: url)
            }
        } catch {
            failed += 1
            print("  FAIL: invalid Mind source fixture threw: \(error)")
        }

        // Test: Mind's Cloudflare values only fill gaps, and its empty token never replaces Nest's.
        do {
            let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("nest-mind-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }
            let data = directory.appendingPathComponent("data")
            try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
            try Data(#"{"apiToken": "", "zoneId": "mind-zone", "accountId": "mind-account", "tunnelId": "mind-id", "tunnelDomain": "mind-id.cfargotunnel.com"}"#.utf8)
                .write(to: data.appendingPathComponent("cloudflare.json"))
            let configPath = directory.appendingPathComponent("config.yml").path
            try "tunnel: live-name\ncredentials-file: /tmp/live.json\ningress:\n  - service: http_status:404\n"
                .write(toFile: configPath, atomically: true, encoding: .utf8)
            var settings = AppSettings()
            settings.cloudflareSettings = CloudflareSettings(apiToken: "nest-token", accountId: "nest-account", tunnelName: "nest-name", configPath: configPath)
            let payload = try MindImportService.buildPayload(from: directory, existingSites: [], currentSettings: settings)
            let imported = payload.cloudflareSettings
            assert(imported.apiToken == "nest-token", "an empty Mind token keeps Nest's token")
            assert(imported.accountId == "nest-account" && imported.tunnelName == "nest-name", "values set in Nest are kept")
            assert(imported.zoneId == "mind-zone" && imported.tunnelId == "mind-id", "empty Nest fields are filled from Mind")
            assert(imported.credentialsFilePath == "/tmp/live.json", "empty Nest fields are filled from the live config")

            let filled = CloudflareSettings(zoneId: "zone").fillingEmptyFields(from: CloudflareSettings(apiToken: "token", zoneId: "other", accountId: "account"))
            assert(filled.apiToken == "token" && filled.zoneId == "zone" && filled.accountId == "account", "fillingEmptyFields only fills empty fields")
        } catch {
            failed += 1
            print("  FAIL: Mind Cloudflare merge threw: \(error)")
        }

        return (passed, failed)
    }
}
