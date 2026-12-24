import Foundation

public struct ProjectCommandSpec: Equatable, Sendable {
    public var programArguments: [String]
    public var environmentOverrides: [String: String]

    public init(programArguments: [String], environmentOverrides: [String: String]) {
        self.programArguments = programArguments
        self.environmentOverrides = environmentOverrides
    }
}

public enum ProjectCommandResolver {
    /// Detected dev servers listen on loopback only; see `ProjectLaunchPlanner`.
    public static let loopbackHost = "127.0.0.1"

    private struct ParsedProjectCommand: Sendable {
        let arguments: [String]
        let environmentAssignments: [String: String]
    }

    public static func resolve(command: String, directory: String, port: Int) -> ProjectCommandSpec {
        if !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if let parsed = parseCommand(command) {
                return directCommand(arguments: parsed.arguments, environmentOverrides: parsed.environmentAssignments)
            }

            return ProjectCommandSpec(
                programArguments: ["/bin/zsh", "-c", command],
                environmentOverrides: [:]
            )
        }

        let packagePath = (directory as NSString).appendingPathComponent("package.json")
        guard
            let data = FileManager.default.contents(atPath: packagePath),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return directCommand(arguments: ["bun", "run", "start"])
        }

        let dependencies = (json["dependencies"] as? [String: Any] ?? [:]).merging(
            json["devDependencies"] as? [String: Any] ?? [:]
        ) { current, _ in current }
        let scripts = json["scripts"] as? [String: Any] ?? [:]

        if dependencies["next"] != nil {
            return directCommand(arguments: ["bun", "x", "next", "start", "-H", loopbackHost, "-p", "\(port)"])
        }
        if dependencies["vite"] != nil {
            return directCommand(arguments: ["bun", "x", "vite", "--host", loopbackHost, "--port", "\(port)"])
        }
        if scripts["start"] != nil {
            return directCommand(arguments: ["bun", "run", "start"])
        }
        if scripts["dev"] != nil {
            return directCommand(arguments: ["bun", "run", "dev"])
        }

        return directCommand(arguments: ["bun", "run", "start"])
    }

    private static let systemPathDirectories = ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]

    /// User and Homebrew tools come before macOS's own binaries, whatever PATH Nest inherited.
    /// A GUI launch inherits only the system directories, which would otherwise shadow Homebrew.
    public static func launchPath(inheritedPath: String = ProcessInfo.processInfo.environment["PATH"] ?? "") -> String {
        let homeDirectory = NSHomeDirectory()
        let inherited = inheritedPath.split(separator: ":").map(String.init)
        let candidates = inherited.filter { !systemPathDirectories.contains($0) } + [
            "\(homeDirectory)/.bun/bin",
            "\(homeDirectory)/.local/bin",
            AppSettings.nestBinDirectory,
            "/opt/homebrew/bin",
            "/opt/homebrew/sbin",
            "/usr/local/bin"
        ] + systemPathDirectories

        var seen: Set<String> = []
        var components: [String] = []

        for part in candidates where !part.isEmpty {
            if seen.insert(part).inserted {
                components.append(part)
            }
        }

        return components.joined(separator: ":")
    }

    private static func directCommand(
        arguments: [String],
        environmentOverrides: [String: String] = [:]
    ) -> ProjectCommandSpec {
        guard let executable = arguments.first else {
            return ProjectCommandSpec(
                programArguments: ["/bin/zsh", "-c", "exit 1"],
                environmentOverrides: environmentOverrides
            )
        }

        let programArguments: [String]
        if executable.contains("/") {
            programArguments = arguments
        } else {
            programArguments = ["/usr/bin/env"] + arguments
        }

        return ProjectCommandSpec(
            programArguments: programArguments,
            environmentOverrides: environmentOverrides
        )
    }

    /// Validate only literal environment assignments at the start of the command.
    /// An argument containing PORT= is not an override, and shell expansions stay dynamic.
    static func explicitPort(in command: String) -> String? {
        parseCommand(command, assignmentsOnly: true)?.environmentAssignments["PORT"]
    }

    /// Whitespace inside a substitution belongs to its assignment. Skip the
    /// complete expression without expanding it or treating its contents as PORT.
    private static func skipExpansion(_ first: Character, in rest: inout Substring) -> Bool {
        var ends: [Character] = []
        if first == "`" {
            ends.append("`")
        } else if rest.first == "(" || rest.first == "{" {
            ends.append(rest.removeFirst() == "(" ? ")" : "}")
        }
        while let end = ends.last {
            guard let c = rest.popFirst() else { return false }
            if c == end {
                ends.removeLast()
            } else if end == "'" {
                continue
            } else if c == "\\" {
                guard rest.popFirst() != nil else { return false }
            } else if c == "`" || c == "\"" || (c == "'" && end != "\"") {
                ends.append(c)
            } else if c == "$" && (rest.first == "(" || rest.first == "{") {
                ends.append(rest.removeFirst() == "(" ? ")" : "}")
            } else if c == "(" && end == ")" {
                ends.append(")")
            }
        }
        return true
    }

    private static let shellWords: Set<String> = [
        ".", "alias", "builtin", "case", "cd", "command", "eval", "exec", "export", "for", "function", "if", "noglob",
        "repeat", "set", "setopt", "source", "trap", "typeset", "ulimit", "umask", "unset", "until", "while"
    ]

    private static func parseCommand(_ command: String, assignmentsOnly: Bool = false) -> ParsedProjectCommand? {
        var tokens: [String] = []
        // Full command resolution still delegates expansions to zsh. For validation only,
        // an expansion makes just that assignment unknown, not every other literal.
        var dynamicTokens: Set<Int> = []
        var current = ""
        var inSingleQuotes = false
        var inDoubleQuotes = false
        var isEscaping = false
        var isEscapingInDoubleQuotes = false
        var tokenStarted = false
        let shellOnlyCharacters = CharacterSet(charactersIn: "|&;<>$`~*?[]\n")
        // Inside double quotes a shell still expands $ and `, and a backslash only escapes these.
        let doubleQuoteExpansions: Set<Character> = ["$", "`"]
        let doubleQuoteEscapable: Set<Character> = ["$", "`", "\"", "\\", "\n"]

        var rest = command[...]
        while let character = rest.popFirst() {
            if isEscaping {
                current.append(character)
                isEscaping = false
                continue
            }

            if isEscapingInDoubleQuotes {
                if !doubleQuoteEscapable.contains(character) { current.append("\\") }
                current.append(character)
                isEscapingInDoubleQuotes = false
                continue
            }

            if inSingleQuotes {
                if character == "'" {
                    inSingleQuotes = false
                } else {
                    current.append(character)
                }
                continue
            }

            if doubleQuoteExpansions.contains(character) {
                guard assignmentsOnly, skipExpansion(character, in: &rest) else { return nil }
                dynamicTokens.insert(tokens.count)
                current.append(character)
                tokenStarted = true
                continue
            }

            if inDoubleQuotes {
                if character == "\"" {
                    inDoubleQuotes = false
                } else if character == "\\" {
                    isEscapingInDoubleQuotes = true
                } else {
                    current.append(character)
                }
                continue
            }

            if character == "\\" {
                isEscaping = true
                tokenStarted = true
                continue
            }

            if character == "'" {
                inSingleQuotes = true
                tokenStarted = true
                continue
            }

            if character == "\"" {
                inDoubleQuotes = true
                tokenStarted = true
                continue
            }

            // A `#` starting a word begins a shell comment.
            if character == "#" && !tokenStarted {
                return nil
            }

            // Groups, subshells and brace expansion.
            if !assignmentsOnly && "(){}".contains(character) { return nil }

            if assignmentsOnly && ";&|<>\n".contains(character) { break }
            if character.unicodeScalars.allSatisfy(shellOnlyCharacters.contains) {
                guard assignmentsOnly else { return nil }
                dynamicTokens.insert(tokens.count)
            }

            if character.isWhitespace {
                if tokenStarted {
                    if assignmentsOnly && parseEnvironmentAssignment(current) == nil {
                        // Stop at the executable so expansions in its arguments cannot
                        // hide a literal PORT assignment that precedes it.
                        guard ["env", "/usr/bin/env", "export"].contains(current) else { break }
                    } else {
                        tokens.append(current)
                    }
                    current.removeAll(keepingCapacity: true)
                }
                tokenStarted = false
                continue
            }

            current.append(character)
            tokenStarted = true
        }

        guard !isEscaping, !isEscapingInDoubleQuotes, !inSingleQuotes, !inDoubleQuotes else { return nil }

        if tokenStarted {
            tokens.append(current)
        }

        guard !tokens.isEmpty else { return nil }

        var environmentAssignments: [String: String] = [:]
        var argumentStartIndex = 0

        while argumentStartIndex < tokens.count,
              let assignment = parseEnvironmentAssignment(tokens[argumentStartIndex]) {
            // The final assignment wins, including a dynamic override of an earlier literal.
            environmentAssignments[assignment.key] = dynamicTokens.contains(argumentStartIndex) ? nil : assignment.value
            argumentStartIndex += 1
        }

        let arguments = Array(tokens.dropFirst(argumentStartIndex))
        guard assignmentsOnly || !arguments.isEmpty else { return nil }
        // There is no program by these names to launch; only a shell understands them.
        if !assignmentsOnly, let first = arguments.first, shellWords.contains(first) { return nil }

        return ParsedProjectCommand(
            arguments: arguments,
            environmentAssignments: environmentAssignments
        )
    }

    private static func parseEnvironmentAssignment(_ token: String) -> (key: String, value: String)? {
        guard let separatorIndex = token.firstIndex(of: "=") else { return nil }
        let key = String(token[..<separatorIndex])
        let value = String(token[token.index(after: separatorIndex)...])

        guard isValidEnvironmentKey(key) else { return nil }
        return (key, value)
    }

    private static func isValidEnvironmentKey(_ key: String) -> Bool {
        guard let first = key.first else { return false }
        guard first == "_" || first.isLetter else { return false }
        return key.dropFirst().allSatisfy { $0 == "_" || $0.isLetter || $0.isNumber }
    }
}
