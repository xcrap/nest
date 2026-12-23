import Foundation
import NestLib

enum RouteExplanationTests {
    static func runAll() -> (passed: Int, failed: Int) {
        var passed = 0, failed = 0
        func check(_ condition: Bool, _ message: String) {
            if condition { passed += 1 }
            else { failed += 1; print("  FAIL: \(message)") }
        }
        let site = Site(name: "Store", domain: "shop.test", rootPath: "/work/shop", status: .running)
        let project = AppProject(name: "Dashboard", hostname: "dash.example.org", directory: "/work/dashboard",
                                 port: 5173, localDomain: "dash.test")
        let routes = [
            TunnelRoute(kind: .php, subdomain: "preview", publicDomain: "example.org",
                        localDomain: "shop.test", originPort: 443, linkedSiteDomain: site.domain),
            TunnelRoute(kind: .app, subdomain: "dashboard", publicDomain: "example.org",
                        localDomain: "old.example.org", originPort: 3030, active: false, linkedProjectID: project.id)
        ]
        let servers = Data("""
        {"srv0":{"listen":[":8443"],"routes":[
          {"match":[{"host":["shop.test"]}],"handle":[{"handler":"subroute","routes":[
            {"handle":[{"handler":"vars","root":"/work/shop/public"}]}
          ]}]},
          {"match":[{"host":["dash.test"]}],"handle":[{"handler":"subroute","routes":[
            {"handle":[{"handler":"reverse_proxy","upstreams":[{"dial":"127.0.0.1:5174"}]}]}
          ]}]},
          {"match":[{"host":["other.test"]}],"handle":[{"handler":"vars","root":"/unrelated"}]}
        ]}}
        """.utf8)
        let files = [
            "/etc/overrides/store.caddy": "# shop.test\n\nhttps://SHOP.TEST:443, another.test { # sensitive text\n}",
            "/etc/overrides/old.caddy.disabled": "shop.test {",
            "/etc/overrides/other.caddy": "oldshop.test {\n}\nshop.test.example.org {"
        ]
        var inspectedPorts: [Int] = []
        let observed = RouteExplanation.Observation(servers: servers, overrides: files) { ports in
            inspectedPorts = ports
            return [8443: ["frankenphp (PID 2)"], 5174: ["node (PID 42)"]]
        }
        func report(_ hostname: String, _ observation: RouteExplanation.Observation?) -> RouteExplanation {
            RouteExplanation(hostname: hostname, sites: [site], projects: [project], routes: routes, observation: observation)
        }

        let shop = report(" SHOP.test. ", observed)
        check(shop.hostname == "shop.test" && shop.text.contains("Root /work/shop/public"), "normalizes input and finds nested PHP root")
        check(!shop.rows.contains(where: \.warning), "matching root and listener have no warnings")
        check(!shop.text.contains("/unrelated") && !shop.text.contains("5174"), "unrelated routes are excluded")
        check(shop.rows.first { $0.label == "Override references" }?.detail == "/etc/overrides/store.caddy:3",
              "override matches use whole hostnames and exact line numbers excluding comments and disabled files")
        check(!shop.text.contains("sensitive"), "report never includes the override text")
        check(inspectedPorts == [8443] && shop.text.contains("frankenphp (PID 2)"), "shows the PHP listener identity")
        check(shop.text.contains("preview.example.org (enabled)") && !shop.text.contains("dashboard.example.org"), "only related public routes appear")
        let php = report("preview.example.org", observed)
        check(php.text.contains("Host shop.test") && php.text.contains("Root /work/shop/public"), "public hostname follows the linked site")
        let dash = report("dashboard.example.org", observed)
        check(dash.text.contains("Dashboard") && dash.text.contains("dash.test") && dash.text.contains("http://localhost:5173"),
              "public hostname follows the current project port even for disabled routes")
        check(dash.text.contains("dashboard.example.org (disabled)") && !dash.text.contains("3030"), "disabled public route remains labelled")
        check(inspectedPorts == [5173, 5174] && dash.text.contains("node (PID 42)"), "checks both saved and active ports")
        check(dash.rows.contains { $0.warning && $0.label == "TCP 5173" }, "warns about a missing socket")
        check(dash.rows.contains { $0.warning && $0.label == "Difference" }, "warns when Caddy still points at another port")
        check(report("dash.example.org", observed).text.contains("Proxy to 127.0.0.1:5174"), "project hostname resolves its local proxy")
        let missing = report("missing.test", observed)
        check(missing.text.contains("No matching site") && missing.text.contains("No matching host"), "unknown domain has a clear diagnostic")
        let unavailable = RouteExplanation.Observation(servers: nil, overrides: nil) { _ in
            throw ConfigurationFailure("Listener check failed")
        }
        let offline = report("shop.test", unavailable)
        check(offline.text.contains("admin API") && offline.text.contains("Listener check failed") &&
              !offline.text.contains("No visible listener"), "failed checks differ from a missing route or listener")
        let fixture = report("shop.test", nil)
        check(fixture.text.contains("Fixture") && !fixture.text.contains("Active Caddy") && fixture.text.contains("Store"),
              "fixture mode uses saved records only")
        var disabled = site
        disabled.status = .stopped
        let stale = RouteExplanation(hostname: site.domain, sites: [disabled], projects: [], routes: [], observation: observed)
        check(stale.rows.contains { $0.warning && $0.detail.contains("disabled") }, "warns if a disabled domain is still being served")
        let publicOff = RouteExplanation(hostname: "preview.example.org", sites: [disabled], projects: [], routes: routes, observation: nil)
        check(publicOff.rows.contains { $0.warning && $0.label == "Site" && $0.detail.contains("blank page") }, "warns when a public address points at a disabled site")
        let manual = TunnelRoute(kind: .app, subdomain: "custom", publicDomain: "example.org", localDomain: project.hostname,
                                 originPort: 8090, linkMode: .manual)
        let manualReport = RouteExplanation(hostname: manual.publicHostname, sites: [], projects: [project],
                                             routes: [manual], observation: observed)
        check(inspectedPorts == [8090] && !manualReport.text.contains("Dashboard"), "a manual origin cannot inherit a similarly named project")
        return (passed, failed)
    }
}
