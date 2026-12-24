import Foundation
import NestLib

enum ProjectCommandResolverTests {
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

        // Test: parses simple commands without involving a shell.
        do {
            let spec = ProjectCommandResolver.resolve(
                command: "NODE_ENV=production bun run start --host 0.0.0.0",
                directory: "/tmp/missing",
                port: 3999
            )
            assert(spec.programArguments == ["/usr/bin/env", "bun", "run", "start", "--host", "0.0.0.0"], "should parse direct command arguments")
            assert(spec.environmentOverrides["NODE_ENV"] == "production", "should parse environment assignments")
        }

        // Test: falls back to shell when command uses shell-only operators.
        do {
            let command = "bun run build && bun run start"
            let spec = ProjectCommandResolver.resolve(command: command, directory: "/tmp/missing", port: 3999)
            assert(spec.programArguments == ["/bin/zsh", "-c", command], "should preserve shell commands")
            assert(spec.environmentOverrides.isEmpty, "shell fallback should not parse env overrides")
        }

        // Test: shell keywords, groups and brace expansion need a shell too.
        do {
            for command in ["exec node server.js", "source .env", "cd api", "(cd api)", "{ node server.js }", "node {a,b}.js", "PORT=3999 exec node server.js"] {
                let spec = ProjectCommandResolver.resolve(command: command, directory: "/tmp/missing", port: 3999)
                assert(spec.programArguments == ["/bin/zsh", "-c", command], "should run in a shell: \(command)")
            }
            let quoted = ProjectCommandResolver.resolve(command: "node '{a}' \"(b)\"", directory: "/tmp/missing", port: 3999)
            assert(quoted.programArguments == ["/usr/bin/env", "node", "{a}", "(b)"], "quoted braces stay literal")
        }

        // Test: expansions inside double quotes need a shell.
        do {
            for command in ["bun run dev --port \"$PORT\"", "node \"$(pwd)/server.js\"", "node `which app`"] {
                let spec = ProjectCommandResolver.resolve(command: command, directory: "/tmp/missing", port: 3999)
                assert(spec.programArguments == ["/bin/zsh", "-c", command], "should run \(command) through zsh")
            }
        }

        // Test: a word starting with # is a comment, which only a shell understands.
        do {
            let command = "bun run dev # local only"
            let spec = ProjectCommandResolver.resolve(command: command, directory: "/tmp/missing", port: 3999)
            assert(spec.programArguments == ["/bin/zsh", "-c", command], "should treat # comments as shell syntax")
            let hashInWord = ProjectCommandResolver.resolve(command: "node app.js --tag=a#b", directory: "/tmp/missing", port: 3999)
            assert(hashInWord.programArguments == ["/usr/bin/env", "node", "app.js", "--tag=a#b"], "should keep # inside a word")
        }

        // Test: a backslash inside double quotes only escapes $, `, ", \\ and newline.
        do {
            let spec = ProjectCommandResolver.resolve(command: #"node "a\b" "say \"hi\"""#, directory: "/tmp/missing", port: 3999)
            assert(spec.programArguments == ["/usr/bin/env", "node", #"a\b"#, #"say "hi""#], "should keep other backslashes like a shell")
        }

        // Explicit empty arguments must retain their position, including at the end.
        do {
            for command in [#"/usr/bin/printf '<%s>|<%s>\n' '' second"#,
                            #"/usr/bin/printf '<%s>|<%s>\n' first """#,
                            #"/usr/bin/printf '<%s>|<%s>\n' "" '' "#] {
                let spec = ProjectCommandResolver.resolve(command: command, directory: "/tmp", port: 3999)
                let actual = SystemProcess.capture(spec.programArguments[0], arguments: Array(spec.programArguments.dropFirst()))
                let expected = SystemProcess.capture("/bin/zsh", arguments: ["-c", command])
                assert(actual == expected && actual.status == 0, "empty argument command behaves like the shell: \(command)")
                assert(spec.programArguments.count == 4, "empty arguments stay in argv, including trailing ones")
            }
        }

        // Test: Homebrew and user tools come before macOS's own binaries.
        do {
            let path = ProjectCommandResolver.launchPath(inheritedPath: "/usr/bin:/bin:/usr/sbin:/sbin").split(separator: ":").map(String.init)
            assert(path.firstIndex(of: "/opt/homebrew/bin")! < path.firstIndex(of: "/usr/bin")!, "Homebrew should precede /usr/bin for GUI launches")
            let custom = ProjectCommandResolver.launchPath(inheritedPath: "/Users/me/.nvm/bin:/usr/bin").split(separator: ":").map(String.init)
            assert(custom.first == "/Users/me/.nvm/bin", "custom inherited entries should stay first")
            assert(Set(custom).count == custom.count, "should not repeat PATH entries")
        }

        // Test: detects common JS frameworks from package.json.
        do {
            let directory = temporaryDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let package = #"{"dependencies":{"vite":"latest"},"scripts":{"dev":"vite"}}"#
            try Data(package.utf8).write(to: directory.appendingPathComponent("package.json"))

            let spec = ProjectCommandResolver.resolve(command: "", directory: directory.path, port: 5173)
            assert(spec.programArguments == ["/usr/bin/env", "bun", "x", "vite", "--host", "127.0.0.1", "--port", "5173"], "should detect vite projects on loopback")

            let next = #"{"dependencies":{"next":"latest"}}"#
            try Data(next.utf8).write(to: directory.appendingPathComponent("package.json"))
            let nextSpec = ProjectCommandResolver.resolve(command: "", directory: directory.path, port: 3000)
            assert(nextSpec.programArguments == ["/usr/bin/env", "bun", "x", "next", "start", "-H", "127.0.0.1", "-p", "3000"], "should detect next projects on loopback")
        } catch {
            failed += 1
            print("  FAIL: package detection test threw: \(error)")
        }

        return (passed, failed)
    }

    private static func temporaryDirectory() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("nest-command-\(UUID().uuidString)", isDirectory: true)
    }
}
