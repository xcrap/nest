import Foundation
import NestLib

@MainActor
enum TunnelSyncPreviewTests {
    static func runAll() async -> (passed: Int, failed: Int) {
        var passed = 0, failed = 0
        func check(_ condition: Bool, _ message: String) {
            if condition { passed += 1 } else { failed += 1; print("  FAIL: \(message)") }
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PreviewProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let settings = CloudflareSettings(apiToken: "fixture-token", zoneId: String(repeating: "b", count: 32),
            accountId: String(repeating: "c", count: 32), tunnelId: "12345678-2222-4444-aaaa-123456789012",
            tunnelName: "Preview", tunnelDomain: "fixture.cfargotunnel.com",
            configPath: "/tmp/preview.yml", credentialsFilePath: "/tmp/private.json")
        let app = TunnelRoute(kind: .app, subdomain: "app", publicDomain: "example.com",
                              localDomain: "app.test", originPort: 3000)
        let shop = TunnelRoute(kind: .php, subdomain: "shop", publicDomain: "example.com",
                               localDomain: "shop.test", originPort: 443)
        let appRule = #"{"hostname":"app.example.com","service":"http://localhost:3000","originRequest":{"httpHostHeader":"app.test","noTLSVerify":false}}"#
        let shopRule = #"{"hostname":"shop.example.com","service":"https://localhost:443","originRequest":{"httpHostHeader":"shop.test","noTLSVerify":true}}"#
        let fallback = #"{"service":"http_status:404"}"#
        func result(_ rules: [String]) -> String {
            #"{"config":{"ingress":[\#(rules.joined(separator: ","))],"warp-routing":{"enabled":true,"other":3},"originRequest":{"connectTimeout":13}}}"#
        }
        func preview(_ rules: [String], routes: [TunnelRoute], target: CloudflareSettings? = nil) async throws -> TunnelSyncPreview {
            PreviewProtocol.reset([result(rules)])
            return try await CloudflareService.previewTunnel(settings: target ?? settings, routes: routes,
                sites: [], projects: [], session: session)
        }
        do {
            let unchanged = try await preview([appRule, shopRule, fallback], routes: [shop, app])
            check(PreviewProtocol.methods == ["GET"], "preview only reads the configuration")
            check(!unchanged.hasChanges && !unchanged.requiresConfirmation && unchanged.hasRemoteRoutes,
                  "equivalent default options and catchall do not cause false changes")
            let added = try await preview([fallback], routes: [app])
            check(!added.hasRemoteRoutes && !added.requiresConfirmation && added.changes.first?.kind == .add,
                  "adding a route above the default fallback is additive")
            let reordered = try await preview([shopRule, appRule, fallback], routes: [shop, app])
            check(reordered.requiresConfirmation && reordered.changes.map(\.kind) == [.reorder],
                  "reordering remote rules is visible")
            let custom = try await preview([#"{"service":"http_status:403"}"#], routes: [])
            check(custom.hasRemoteRoutes && custom.requiresConfirmation && custom.summary.contains("403")
                  && custom.summary.contains("404"), "a custom fallback is never silently replaced")
            let modified = try await preview([
                #"{"hostname":"app.example.com","service":"http://localhost:4100","originRequest":{"httpHostHeader":"old.test","connectTimeout":2}}"#,
                fallback
            ], routes: [app])
            check(modified.requiresConfirmation && modified.changes.count == 1
                  && ["4100", "3000", "old.test", "app.test", "connectTimeout"].allSatisfy { modified.summary.contains($0) },
                  "a changed destination, header and custom options are visible")
            let optionOnly = try await preview([
                appRule.replacingOccurrences(of: "false", with: "true"), fallback
            ], routes: [app])
            check(optionOnly.requiresConfirmation && optionOnly.summary.contains("TLS"), "TLS option changes trigger confirmation")
            let removed = try await preview([appRule, shopRule, fallback], routes: [])
            check(removed.requiresConfirmation && removed.importableRoutes.map(\.publicHostname) == ["app.example.com", "shop.example.com"]
                  && removed.importableRoutes.allSatisfy { $0.linkMode == .manual }, "exact local origins are importable as manual routes")
            let roundTrip = try await preview([appRule, shopRule, fallback], routes: removed.importableRoutes)
            check(roundTrip == unchanged && roundTrip.confirmationID == unchanged.confirmationID,
                  "imported routes reproduce the approved ingress without depending on random IDs or dates")
            var disabled = app
            disabled.active = false
            let excluded = try await preview([appRule, fallback], routes: [disabled])
            check(excluded.importableRoutes.isEmpty && excluded.requiresConfirmation, "an inactive local route reserves its hostname")
            let unsupported = try await preview([
                appRule, appRule, shopRule.replacingOccurrences(of: "true", with: "false"),
                #"{"hostname":"path.example.com","path":"^/api","service":"http://localhost:3000","originRequest":{"httpHostHeader":"api.test"}}"#,
                #"{"hostname":"*.example.com","service":"http://localhost:3000","originRequest":{"httpHostHeader":"app.test"}}"#,
                #"{"hostname":"other.example.com","service":"https://user:password@other.example.com:81/private?key=sensitive"}"#,
                fallback
            ], routes: [])
            check(unsupported.importableRoutes.isEmpty && unsupported.requiresConfirmation && unsupported.summary.contains("path")
                  && unsupported.summary.contains("shares its hostname"), "duplicates, wildcards, path rules and unsupported origins stay out of import")
            check(!["password", "sensitive", settings.apiToken, settings.credentialsFilePath].contains { unsupported.summary.contains($0) },
                  "the summary excludes credentials")
            var rotated = settings
            rotated.apiToken = "replacement"
            let same = try await preview([appRule, shopRule, fallback], routes: [], target: rotated)
            check(same == removed, "credential rotation does not alter the fingerprint")
            rotated.tunnelId = String(repeating: "d", count: 32)
            let other = try await preview([appRule, shopRule, fallback], routes: [], target: rotated)
            check(other != removed, "a different target cannot reuse an approval")

            PreviewProtocol.reset([result([shopRule, fallback])])
            do {
                try await CloudflareService.publishTunnel(settings: settings, routes: [app], sites: [], projects: [], session: session)
                check(false, "direct calls must also confirm removal")
            } catch {
                check(PreviewProtocol.methods == ["GET"] && error.localizedDescription.contains("confirm"),
                      "the service blocks an unapproved removal before DNS")
            }
            PreviewProtocol.reset([result([appRule, shopRule, fallback])])
            try await CloudflareService.pushTunnelConfiguration(settings: settings, routes: [app, shop], sites: [], projects: [],
                                                                 approvedPreview: unchanged, session: session)
            check(PreviewProtocol.methods == ["GET"], "matching rules do not require a replacement write")
            PreviewProtocol.reset([result([shopRule, fallback])])
            do {
                try await CloudflareService.publishTunnel(settings: settings, routes: [app], sites: [], projects: [],
                    approvedPreview: added, session: session)
                check(false, "a stale preview must fail before DNS")
            } catch {
                check(PreviewProtocol.methods == ["GET"] && error.localizedDescription.contains("preview"),
                      "stale approval blocks all DNS and ingress writes")
            }
            PreviewProtocol.reset([result([fallback]), result([shopRule, fallback])])
            do {
                try await CloudflareService.publishTunnel(settings: settings, routes: [app], sites: [], projects: [],
                    approvedPreview: added, session: session)
                check(false, "a remote edit during DNS must fail")
            } catch {
                check(PreviewProtocol.methods.contains("POST") && !PreviewProtocol.methods.contains("PUT")
                      && error.localizedDescription.contains("preview"), "a concurrent remote edit prevents the final PUT")
            }
            PreviewProtocol.reset([result([fallback]), result([fallback])])
            try await CloudflareService.publishTunnel(settings: settings, routes: [app], sites: [], projects: [],
                approvedPreview: added, session: session)
            let object = try JSONSerialization.jsonObject(with: PreviewProtocol.putBody) as? [String: Any]
            let published = object?["config"] as? [String: Any]
            let warp = published?["warp-routing"] as? [String: Any]
            let global = published?["originRequest"] as? [String: Any]
            let rules = published?["ingress"] as? [[String: Any]]
            check(warp?["enabled"] as? Bool == true && warp?["other"] as? Int == 3 && global?["connectTimeout"] as? Int == 13,
                  "all WARP and global origin options survive publication")
            check(rules?.count == 2 && rules?.first?["hostname"] as? String == app.publicHostname
                  && rules?.last?["service"] as? String == "http_status:404", "the approved plan is the one published")
        } catch { check(false, "unexpected preview error: \(error)") }

        for malformed in ["{}", #"{"config":{"ingress":"invalid"}}"#, #"{"config":{"ingress":[{}]}}"#] {
            PreviewProtocol.reset([malformed])
            do {
                _ = try await CloudflareService.previewTunnel(settings: settings, routes: [], sites: [], projects: [], session: session)
                check(false, "malformed remote data must not be interpreted as an empty list")
            } catch { check(PreviewProtocol.methods == ["GET"], "malformed remote data fails without writes") }
        }

        // The controller drives the same read path as the CLI. Keep storage, credentials,
        // connector actions and every network call isolated from the installed app.
        func controllerTests() async {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let store = SiteStore(dataDirectory: directory, defaults: AppSettings(cloudflareSettings: settings),
                                  runOneTimeMigrations: false, credentialStore: MemoryCredentialStore(token: settings.apiToken))
            var publications = 0
            let snapshot = result([appRule, #"{"hostname":"custom.example.com","service":"ssh://localhost:22"}"#, fallback])
            PreviewProtocol.reset(Array(repeating: snapshot, count: 4))
            let controller = ProcessController(applyTunnel: { _, _, _, _, _, _ in
                publications += 1
                return "Applied"
            }, previewTunnel: { target, routes, sites, projects in
                try await CloudflareService.previewTunnel(settings: target, routes: routes, sites: sites,
                                                          projects: projects, session: session)
            }, probeRoute: { _ in .reachable(200) })

            func settle() async {
                for _ in 0..<200 where controller.isServiceBusy("Cloudflared") {
                    try? await Task.sleep(for: .milliseconds(5))
                }
                check(!controller.isServiceBusy("Cloudflared"), "preview queue drains")
            }

            controller.previewTunnels(store: store)
            await settle()
            guard let first = controller.tunnelReview else { check(false, "explicit preview opens a review"); return }
            check(publications == 0 && PreviewProtocol.methods == ["GET"] && store.tunnelRoutes.isEmpty,
                  "explicit preview writes nothing")
            controller.cancelTunnelReview(first.id)
            controller.approveTunnelReview(first.id, store: store)
            check(controller.tunnelReview == nil && publications == 0, "a cancelled snapshot cannot be approved")

            controller.applyTunnels(store: store, push: true)
            await settle()
            guard let second = controller.tunnelReview else { check(false, "a removal pauses publication"); return }
            check(second.preview.requiresConfirmation && publications == 0, "automatic publication waits for confirmation")
            controller.importTunnelReview(second.id, store: store)
            controller.markTunnelsPending(store: store, automaticallyApply: true)
            await settle()
            guard let imported = controller.tunnelReview else { check(false, "import creates another preview"); return }
            check(imported.id != second.id && imported.preview.importableRoutes.isEmpty && imported.preview.requiresConfirmation
                  && imported.preview.summary.contains("custom.example.com") && publications == 0,
                  "import previews remaining unsupported removals without publishing")
            check(store.tunnelRoutes.map(\.publicHostname) == [app.publicHostname] && store.tunnelRoutes.first?.linkMode == .manual,
                  "only safe manual routes enter the store")
            controller.approveTunnelReview(second.id, store: store)
            check(controller.tunnelReview?.id == imported.id && publications == 0, "an older sheet cannot approve its replacement")

            _ = store.addTunnelRoute(shop)
            controller.approveTunnelReview(imported.id, store: store)
            await settle()
            check(controller.tunnelReview == nil && publications == 0, "a local edit invalidates an open review")
            controller.previewTunnels(store: store)
            await settle()
            guard let latest = controller.tunnelReview else { check(false, "fresh preview remains possible"); return }
            controller.approveTunnelReview(latest.id, store: store)
            await settle()
            check(publications == 1 && controller.tunnelReview == nil, "only an approved current snapshot publishes")
            check(PreviewProtocol.methods == Array(repeating: "GET", count: 4), "controller reviews use read only requests")

            // An additive change can sync directly only after this target has been reviewed.
            PreviewProtocol.reset(Array(repeating: result([appRule, fallback]), count: 2))
            controller.applyTunnels(store: store, push: true)
            await settle()
            check(publications == 2 && controller.tunnelReview == nil,
                  "an additive change on the approved target can sync automatically")
            store.settings.cloudflareSettings.tunnelId = String(repeating: "e", count: 32)
            controller.applyTunnels(store: store, push: true)
            await settle()
            check(publications == 2 && controller.tunnelReview?.preview.hasRemoteRoutes == true,
                  "switching to a populated target pauses even an additive change")

            // A start on an already matching tunnel still runs DNS and the connector.
            // Only a successful ingress change can allow later additions without review.
            if let review = controller.tunnelReview { controller.cancelTunnelReview(review.id) }
            PreviewProtocol.reset(Array(repeating: result([appRule, shopRule, fallback]), count: 2))
            controller.applyTunnels(store: store, start: true)
            await settle()
            check(publications == 3 && controller.tunnelReview == nil,
                  "starting with matching remote rules needs no replacement review")
            _ = store.addTunnelRoute(TunnelRoute(kind: .app, subdomain: "new", publicDomain: "example.com",
                                                 localDomain: "new.test", originPort: 4000))
            controller.markTunnelsPending(store: store, automaticallyApply: true)
            await settle()
            check(publications == 3 && controller.tunnelReview?.preview.changes.map(\.kind) == [.add],
                  "the first addition after a no change sync must still wait for review")
        }
        await controllerTests()
        return (passed, failed)
    }
}

/// Intercepts every URL, including DNS. Consecutive configuration reads can return different snapshots.
private final class PreviewProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var responses: [String] = []
    private static var seen: [String] = []
    private static var body = Data()
    static var methods: [String] { lock.withLock { seen } }
    static var putBody: Data { lock.withLock { body } }
    static func reset(_ replies: [String]) {
        lock.withLock { responses = replies; seen = []; body = Data() }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let method = request.httpMethod ?? "GET"
        let path = request.url!.path
        let result = Self.lock.withLock { () -> String in
            Self.seen.append(method)
            if method == "PUT" {
                if let data = request.httpBody {
                    Self.body = data
                } else if let stream = request.httpBodyStream {
                    stream.open(); defer { stream.close() }
                    var bytes = [UInt8](repeating: 0, count: 4096)
                    while stream.hasBytesAvailable {
                        let count = stream.read(&bytes, maxLength: bytes.count)
                        if count <= 0 { break }
                        Self.body.append(contentsOf: bytes.prefix(count))
                    }
                }
            }
            if method != "GET" { return "{}" }
            if path.hasSuffix("/configurations") { return Self.responses.isEmpty ? "null" : Self.responses.removeFirst() }
            if path.hasSuffix("/dns_records") { return "[]" }
            return #"{"name":"example.com"}"#
        }
        let data = Data(#"{"success":true,"result":\#(result),"errors":[]}"#.utf8)
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                            cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
