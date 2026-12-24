import Foundation
import NestLib

/// What Nest concludes from slow, missing or late answers about services, projects and PF.
enum ServiceWatchTests {
    @MainActor
    static func runAll() async -> (passed: Int, failed: Int) {
        var passed = 0, failed = 0
        func check(_ condition: Bool, _ message: String) {
            if condition { passed += 1 } else { failed += 1; print("    FAIL: \(message)") }
        }
        func waitFor(_ condition: () -> Bool) async {
            for _ in 0..<400 { if condition() { return }; try? await Task.sleep(for: .milliseconds(5)) }
        }
        func settle() async { try? await Task.sleep(for: .milliseconds(40)) }
        let settings = AppSettings()
        let site = Site(name: "A", domain: "a.test", rootPath: "/tmp/a", documentRoot: ".", status: .running)

        // A probe without an answer
        check(LocalRedirectProbe.adminState(curlStatus: 0) == true && LocalRedirectProbe.adminState(curlStatus: 7) == false, "an answer or a refused connection is conclusive")
        check([28, 124, -1].allSatisfy { LocalRedirectProbe.adminState(curlStatus: $0) == nil }, "a timeout says nothing about Caddy")
        do {
            var status = ServiceStatusSnapshot(frankenphp: true, mariadb: true, cloudflared: true, projects: ["p": .init(running: true)])
            var captures = 0
            var hooks = ProcessControllerTests.inertHooks()
            hooks.captureStatus = { _, _ in captures += 1; return status }
            let controller = ProcessController(hooks: hooks)
            func refresh() async {
                let before = captures
                controller.refreshStatusSnapshot(settings: settings, projects: [])
                await waitFor { captures == before + 1 }
                await settle()
            }
            await refresh()
            status = ServiceStatusSnapshot(frankenphp: nil, mariadb: nil, cloudflared: nil)
            await refresh()
            check(controller.frankenphpRunning && controller.mariadbRunning && controller.cloudflaredRunning && controller.projectStatuses["p"] == true,
                  "running services and projects stay running when the Mac is too busy to answer")
            status = ServiceStatusSnapshot(frankenphp: false, mariadb: false, cloudflared: false, projects: ["p": .init(running: false)])
            await refresh()
            check(!controller.frankenphpRunning && !controller.mariadbRunning && !controller.cloudflaredRunning && controller.projectStatuses["p"] == false,
                  "a real stop is still shown")
        }
        do {
            let table = (children: [Int32(1): [Int32(100)], 100: [300]], names: Set(["node"]))
            let steady = ProcessSnapshot.capture(listeners: { [3000: [300]] }, jobs: { ["job": 100] }, table: { table })
            check(steady.knowsProject(port: 3000) && steady.listeners[3000] == [300], "a complete snapshot is trusted")
            let reloading = ProcessSnapshot.capture(listeners: { [3000: [250], 4000: [300]] }, jobs: { ["job": 100] }, table: { table })
            check(!reloading.knowsProject(port: 3000) && reloading.knowsProject(port: 4000), "a listener that just exited isn't a conflict")
            check(!ProcessSnapshot.capture(listeners: { nil }, jobs: { [:] }, table: { table }).knowsProject(port: 3000), "a failed port check is unknown")
            check(!ProcessSnapshot.capture(listeners: { [:] }, jobs: { nil }, table: { table }).knowsProject(port: 3000), "a failed job list is unknown")
            check(!ProcessSnapshot.capture(listeners: { [:] }, jobs: { [:] }, table: { nil }).knowsProject(port: 3000), "a failed process table is unknown")
        }

        // The port redirect disappears while Nest is open.
        do {
            var working = true, outcome = PortRedirectRepairOutcome.repaired
            var repairs: [Bool] = []
            var hooks = ProcessControllerTests.inertHooks()
            hooks.isCaddyRunning = { true }
            hooks.isRedirectWorking = { working }
            hooks.repairPortRedirect = { repairs.append($0); return outcome }
            let controller = ProcessController(hooks: hooks)
            await controller.verifyPortRedirect()
            check(repairs.isEmpty, "nothing is checked while FrankenPHP is stopped")
            controller.frankenphpRunning = true
            await controller.verifyPortRedirect()
            check(repairs.isEmpty && controller.frankenphpError == nil, "a working redirect needs no repair")
            working = false
            await controller.verifyPortRedirect()
            check(repairs == [false] && controller.frankenphpError == nil, "a lost redirect is repaired without a prompt")
            outcome = .suppressed
            await controller.verifyPortRedirect()
            check(controller.frankenphpError == PortRedirectRepairOutcome.needsPassword.message, "without the helper, the user is told how to restore it")
            await controller.verifyPortRedirect()
            check(repairs.count == 2, "a repair that didn't help isn't repeated every minute")
            working = true
            await controller.verifyPortRedirect()
            check(controller.frankenphpError == nil, "the error goes once the redirect works again")

            working = false
            await controller.verifyPortRedirect()
            check(controller.frankenphpError != nil, "a second loss is reported")
            working = true
            controller.recheckPortRedirect()
            await waitFor { controller.frankenphpError == nil }
            check(controller.frankenphpError == nil, "fixing it in Environment clears the error at once")
        }
        do {
            var answers = [false, true], repairs = 0
            var hooks = ProcessControllerTests.inertHooks()
            hooks.isRedirectWorking = { answers.isEmpty ? true : answers.removeFirst() }
            hooks.repairPortRedirect = { _ in repairs += 1; return .repaired }
            let controller = ProcessController(hooks: hooks)
            controller.frankenphpRunning = true
            await controller.verifyPortRedirect()
            check(repairs == 0, "one slow answer doesn't start a repair")
        }
        do {
            var repairs = 0
            var hooks = ProcessControllerTests.inertHooks()
            hooks.isCaddyRunning = { true }
            hooks.isRedirectWorking = { repairs > 0 }
            hooks.repairPortRedirect = { _ in repairs += 1; return .repaired }
            let controller = ProcessController(hooks: hooks)
            let watch = Task { await controller.watchPortRedirect(every: .milliseconds(5)) }
            await waitFor { repairs == 1 }
            watch.cancel()
            check(controller.frankenphpRunning && repairs == 1, "the watch notices a FrankenPHP started elsewhere and repairs its ports")
        }
        check(PFRestorePlanner.promptOutcome(status: 1, output: "pfctl: pf already enabled", redirectWorking: true) == .repaired,
              "a repair that worked is not reported as failed when PF was already on")

        // Slow and short-lived starts
        do {
            var up = false, captures = 0
            var hooks = ProcessControllerTests.inertHooks()
            hooks.isCaddyRunning = { up }
            hooks.captureStatus = { _, _ in captures += 1; return ServiceStatusSnapshot(frankenphp: up, mariadb: false, cloudflared: false) }
            let controller = ProcessController(hooks: hooks)
            controller.startFrankenPHP(settings: settings, sites: [site], projects: [])
            await waitFor { controller.frankenphpError != nil && !controller.isServiceBusy("FrankenPHP") }
            check(controller.frankenphpError?.contains("did not become ready") == true, "a start that takes too long is reported")
            up = true
            controller.refreshStatusSnapshot(settings: settings, projects: [])
            await waitFor { controller.frankenphpRunning }
            await settle()
            check(controller.frankenphpError == nil && controller.caddyApplyState == .applied("Applied to Caddy"), "a late start clears the failure completely")
        }
        do {
            var answers: [Bool?] = [false, nil, true, false]
            var hooks = ProcessControllerTests.inertHooks()
            hooks.isMariaDBRunning = { answers.isEmpty ? false : answers.removeFirst() }
            let controller = ProcessController(hooks: hooks)
            controller.startMariaDB(serverBinary: "/bin/ls")
            await waitFor { controller.mariadbError != nil && !controller.isServiceBusy("MariaDB") }
            check(controller.mariadbError?.contains("right after starting") == true && !controller.mariadbRunning, "MariaDB exiting during its start is an error")
        }
        do {
            var up = true, captures = 0
            var hooks = ProcessControllerTests.inertHooks()
            hooks.isMariaDBRunning = { true }
            hooks.captureStatus = { _, _ in captures += 1; return ServiceStatusSnapshot(frankenphp: false, mariadb: up, cloudflared: false) }
            let controller = ProcessController(hooks: hooks)
            func refresh() async {
                let before = captures
                controller.refreshStatusSnapshot(settings: settings, projects: [])
                await waitFor { captures == before + 1 }
                await settle()
            }
            controller.startMariaDB(serverBinary: "/bin/ls")
            await waitFor { controller.mariadbRunning && !controller.isServiceBusy("MariaDB") }
            up = false
            await refresh()
            check(controller.mariadbError?.contains("right after starting") == true, "MariaDB exiting seconds later is an error too")
            up = true
            await refresh()
            check(controller.mariadbError != nil, "a crash loop keeps its error while launchd retries")
        }
        do {
            let project = AppProject(id: "slow", name: "Slow", hostname: "slow.example.org", directory: "/tmp", port: 43117)
            var running = false, captures = 0
            var hooks = ProcessControllerTests.inertHooks()
            hooks.projectLifecycle = {
                ProjectLifecycleService(listeners: { _ in [] }, ownedPIDs: { _ in [] }, compatibleLabels: { _ in [] }, isAgentInstalled: { _ in false },
                                        startAgent: { _ in .init(status: 0, output: "") }, stopAgent: { _ in .init(status: 0, output: "") },
                                        jobExit: { _ in "exited with code 1" }, logTail: { _ in "" }, pause: { _ in })
            }
            hooks.captureStatus = { _, _ in
                captures += 1
                return ServiceStatusSnapshot(frankenphp: false, mariadb: false, cloudflared: false, projects: ["slow": .init(running: running)])
            }
            let controller = ProcessController(hooks: hooks)
            controller.startProject(project)
            await waitFor { controller.projectError(for: "slow") != nil && !controller.isProjectBusy(project) }
            func refresh() async {
                let before = captures
                controller.refreshStatusSnapshot(settings: settings, projects: [])
                await waitFor { captures == before + 1 }
                await settle()
            }
            await refresh()
            check(controller.projectError(for: "slow") != nil, "a failed start stays visible while the project is down")
            running = true
            await refresh()
            check(controller.isProjectRunning(project) && controller.projectError(for: "slow") == nil, "a project that came up late has no error")
        }

        // Stopping a job that takes its time
        do {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("nest-stop-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            func stop(_ bootout: [CommandResult]) -> (CommandResult, plistLeft: Bool) {
                let plist = directory.appendingPathComponent("job.plist")
                try? Data().write(to: plist)
                var results = bootout
                let result = LaunchAgentService.stop(label: "job", directory: directory.path) { arguments in
                    arguments.first == "bootout" ? results.removeFirst() : .init(status: 0, output: "")
                }
                return (result, FileManager.default.fileExists(atPath: plist.path))
            }
            let slow = stop([.init(status: 36, output: "Boot-out failed: 36: Operation now in progress")])
            check(slow.0.status == 0 && !slow.plistLeft, "a job still shutting down has accepted the stop")
            let gone = stop([.init(status: 5, output: "Input/output error"), .init(status: 3, output: "Boot-out failed: 3: No such process")])
            check(gone.0.status == 0 && !gone.plistLeft, "a job that already went is stopped")
            let refused = stop([.init(status: 1, output: "Not permitted"), .init(status: 1, output: "Not permitted")])
            check(refused.0.status == 1 && refused.plistLeft, "a refused stop is still an error")
        }
        return (passed, failed)
    }
}
