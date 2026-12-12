import Foundation
import NestLib

enum ProjectLaunchPlannerTests {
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

        let project = AppProject(
            id: "my-app",
            name: "My App",
            hostname: "my-app.test",
            directory: "/Users/test/my-app",
            port: 3999,
            command: "NODE_ENV=production bun run start"
        )
        let plan = ProjectLaunchPlanner.plan(for: project, launchPath: "/custom/bin:/usr/bin")

        assert(plan.projectID == "my-app", "should preserve project id")
        assert(plan.projectName == "My App", "should preserve project name")
        assert(plan.port == 3999, "should preserve port")
        assert(plan.definition.label == project.launchAgentLabel, "should use project launch agent label")
        assert(plan.definition.workingDirectory == "/Users/test/my-app", "should set working directory")
        assert(plan.definition.programArguments == ["/usr/bin/env", "bun", "run", "start"], "should build direct command")
        assert(plan.definition.environment["PATH"] == "/custom/bin:/usr/bin", "should set launch path")
        assert(plan.definition.environment["PORT"] == "3999", "should set port environment")
        assert(plan.definition.environment["HOST"] == "127.0.0.1", "should bind dev servers to loopback")
        assert(plan.definition.environment["NODE_ENV"] == "production", "should merge command environment")
        assert(plan.definition.keepAlive == false, "project launch agents should not keep alive")

        var lan = project
        lan.command = "HOST=0.0.0.0 bun run dev"
        let lanPlan = ProjectLaunchPlanner.plan(for: lan, launchPath: "/usr/bin")
        assert(lanPlan.definition.environment["HOST"] == "0.0.0.0", "a command can opt in to network access")

        // Literal overrides affect the launched command, while status and proxy use the form port.
        var changed = project
        let lifecycle = ProjectLifecycleService(
            listeners: { _ in assert(false, "a rejected plan should not inspect ports"); return [] },
            startAgent: { _ in assert(false, "a rejected plan should not bootstrap"); return .init(status: 1, output: "") }
        )
        for command in ["PORT=4000 bun run dev", "NODE_ENV=dev PORT='4000' npm start",
                        "env PORT=4000 node index.js", "PORT=4000 bun run dev --port \"$PORT\"",
                        "export PORT=4000; npm run dev", "PORT=invalid node index.js"] {
            changed.command = command
            let bad = ProjectLaunchPlanner.plan(for: changed, launchPath: "/usr/bin")
            assert(NestValidation.projectIssues(changed).contains { $0.contains("PORT") }, "form should reject \(command)")
            if let issue = bad.portIssue {
                assert(lifecycle.start(bad, timeout: 0).error == issue, "old records should fail before launching \(command)")
            } else {
                assert(false, "missing port warning for \(command)")
            }
        }
        for command in ["PORT=3999 npm start", "PORT=4000 PORT=3999 npm start",
                        "node app.js PORT=4000", "echo 'PORT=4000'", "PORT=\"$PORT\" npm start"] {
            changed.command = command
            assert(NestValidation.projectIssues(changed).isEmpty, "matching, dynamic or nonassignment PORT in \(command)")
        }

        return (passed, failed)
    }
}
