import Foundation
import NestPFCore

let anchorPath = PFConfEditor.anchorPath
let pfConfPath = PFConfEditor.pfConfPath
let pfConfBackupPath = PFConfEditor.pfConfBackupPath
let anchorContents = PFConfEditor.anchorContents

func log(_ message: String) {
    let line = "[nest-pfhelper] \(message)\n"
    FileHandle.standardError.write(line.data(using: .utf8) ?? Data())
}

@discardableResult
func run(_ executable: String, _ args: [String]) -> Int32 {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: executable)
    p.arguments = args
    p.standardOutput = FileHandle.standardOutput
    p.standardError = FileHandle.standardError
    do {
        try p.run()
    } catch {
        log("failed to spawn \(executable): \(error)")
        return -1
    }
    p.waitUntilExit()
    return p.terminationStatus
}

/// Runs a command and returns its standard output; standard error reaches the helper log unless
/// it is asked for too.
func output(_ executable: String, _ args: [String], includingErrors: Bool = false) -> (status: Int32, text: String) {
    let p = Process()
    let pipe = Pipe()
    p.executableURL = URL(fileURLWithPath: executable)
    p.arguments = args
    p.standardOutput = pipe
    p.standardError = includingErrors ? pipe : FileHandle.standardError
    do {
        try p.run()
    } catch {
        log("failed to spawn \(executable): \(error)")
        return (-1, "")
    }
    // Drain before waiting so a full pipe cannot block the child.
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(decoding: data, as: UTF8.self))
}

let referencePath = "/var/db/app.nest.pfhelper.reference"

var bootSession: String {
    let result = output("/usr/sbin/sysctl", ["-n", "kern.bootsessionuuid"])
    return result.status == 0 ? result.text.trimmingCharacters(in: .whitespacesAndNewlines) : ""
}

func savedReference() -> PFConfEditor.EnableReference? {
    (try? String(contentsOfFile: referencePath, encoding: .utf8)).flatMap(PFConfEditor.EnableReference.init(saved:))
}

/// Turns PF on, or keeps it on, with one reference of Nest's own per restart.
func enablePF() -> Int32 {
    let info = output("/sbin/pfctl", ["-s", "info"])
    let session = bootSession
    guard PFConfEditor.needsEnableReference(savedReference(), bootSession: session,
                                            isEnabled: info.status == 0 && PFConfEditor.isEnabled(statusInfo: info.text)) else { return 0 }
    let result = output("/sbin/pfctl", ["-E"], includingErrors: true)
    guard result.status == 0 else {
        log("pfctl -E exited \(result.status): \(result.text)")
        return result.status
    }
    guard !session.isEmpty, let token = PFConfEditor.enableToken(output: result.text) else { return 0 }
    let saved = PFConfEditor.EnableReference(bootSession: session, token: token).saved
    if !FileManager.default.createFile(atPath: referencePath, contents: Data(saved.utf8), attributes: [.posixPermissions: 0o600]) {
        log("could not save \(referencePath)")
    }
    log("enabled PF")
    return 0
}

/// Gives back the reference taken since the last restart, so PF turns off if nobody else needs it.
func releasePF() {
    if let reference = savedReference(), reference.bootSession == bootSession {
        run("/sbin/pfctl", ["-X", reference.token])
    }
    try? FileManager.default.removeItem(atPath: referencePath)
}

func write(_ contents: String, to path: String) throws {
    let directory = (path as NSString).deletingLastPathComponent
    try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    try contents.write(toFile: path, atomically: true, encoding: .utf8)
}

func restore(_ original: String?, to path: String) {
    do {
        if let current = try? readExisting(path)?.text, current == original { return }
        if let original {
            try write(original, to: path)
            log("restored \(path)")
        } else if FileManager.default.fileExists(atPath: path) {
            try FileManager.default.removeItem(atPath: path)
            log("removed \(path)")
        }
    } catch {
        log("failed to restore \(path): \(error)")
    }
}

func rollback(anchor: String?, pfConf: String?) {
    restore(anchor, to: anchorPath)
    restore(pfConf, to: pfConfPath)
}

/// Keeps the first pristine copy (raw bytes) and refuses to continue if it cannot be written.
func backupPFConfIfNeeded(_ original: Data?) throws {
    guard let original, !original.isEmpty, !FileManager.default.fileExists(atPath: pfConfBackupPath) else { return }
    try original.write(to: URL(fileURLWithPath: pfConfBackupPath), options: .atomic)
    log("backed up \(pfConfPath) to \(pfConfBackupPath)")
}

struct UnreadableFile: Error, CustomStringConvertible {
    let path: String
    var description: String { "\(path) exists but is not valid UTF-8; refusing to edit it" }
}

/// nil only when the file does not exist. An existing file that cannot be decoded must never
/// be treated as empty: rewriting it would drop every system rule it contains.
func readExisting(_ path: String) throws -> (text: String, data: Data)? {
    guard FileManager.default.fileExists(atPath: path) else { return nil }
    let data = try Data(contentsOf: URL(fileURLWithPath: path))
    guard let text = String(data: data, encoding: .utf8) else { throw UnreadableFile(path: path) }
    return (text, data)
}

func rollBackAndExit(_ what: String, _ status: Int32) -> Never {
    log("\(what) exited \(status); rolling back")
    rollback(anchor: originalAnchor, pfConf: originalPFConf)
    exit(status)
}

/// Checks the files on disk without changing the rules in use.
func validate(anchor: Bool) {
    let main = run("/sbin/pfctl", ["-nf", pfConfPath])
    if main != 0 { rollBackAndExit("pfctl -nf \(pfConfPath)", main) }
    guard anchor else { return }
    let status = run("/sbin/pfctl", ["-a", PFConfEditor.anchorName, "-nf", anchorPath])
    if status != 0 { rollBackAndExit("pfctl -a \(PFConfEditor.anchorName) -nf \(anchorPath)", status) }
}

/// Any local program can ask launchd to run this helper, so repeating it must change nothing
/// beyond Nest's own rules.
func loadRules() {
    let nat = output("/sbin/pfctl", ["-s", "nat"])
    if nat.status == 0, PFConfEditor.referencesAnchor(natRules: nat.text) {
        let status = run("/sbin/pfctl", ["-a", PFConfEditor.anchorName, "-f", anchorPath])
        if status != 0 { rollBackAndExit("pfctl -a \(PFConfEditor.anchorName) -f \(anchorPath)", status) }
        return
    }
    // The rules in use never consult Nest's anchor; only loading pf.conf can add it.
    log("loading \(pfConfPath): the rules in use don't include Nest's anchor")
    let status = run("/sbin/pfctl", ["-f", pfConfPath])
    if status != 0 {
        log("pfctl -f \(pfConfPath) exited \(status); rolling back")
        rollback(anchor: originalAnchor, pfConf: originalPFConf)
        _ = run("/sbin/pfctl", ["-f", pfConfPath])
        exit(status)
    }
}

let originalAnchor: String?
let originalPFConfFile: (text: String, data: Data)?
do {
    originalAnchor = try readExisting(anchorPath)?.text
    originalPFConfFile = try readExisting(pfConfPath)
} catch {
    log("\(error); no changes made")
    exit(5)
}
let originalPFConf = originalPFConfFile?.text
let currentPFConf = originalPFConf ?? ""

let command = CommandLine.arguments.dropFirst().first ?? "install"

switch command {
case "install", "--install", "repair", "--repair":
    do {
        if originalAnchor != anchorContents {
            try write(anchorContents, to: anchorPath)
            log("wrote \(anchorPath)")
        }

        let updatedPFConf = try PFConfEditor.insertingManagedBlock(into: currentPFConf)
        if updatedPFConf != currentPFConf {
            try backupPFConfIfNeeded(originalPFConfFile?.data)
            try write(updatedPFConf, to: pfConfPath)
            log("updated \(pfConfPath) with Nest anchor")
        }
    } catch {
        log("failed to update PF files: \(error)")
        rollback(anchor: originalAnchor, pfConf: originalPFConf)
        exit(3)
    }

    validate(anchor: true)
    loadRules()
    exit(enablePF())

case "uninstall", "--uninstall":
    do {
        let updatedPFConf = try PFConfEditor.removingManagedBlock(from: currentPFConf)
        if updatedPFConf != currentPFConf {
            try backupPFConfIfNeeded(originalPFConfFile?.data)
            try write(updatedPFConf, to: pfConfPath)
            log("removed Nest anchor wiring from \(pfConfPath)")
        }

        if FileManager.default.fileExists(atPath: anchorPath) {
            try FileManager.default.removeItem(atPath: anchorPath)
            log("removed \(anchorPath)")
        }
    } catch {
        log("failed to uninstall PF files: \(error)")
        rollback(anchor: originalAnchor, pfConf: originalPFConf)
        exit(4)
    }

    validate(anchor: false)
    // The empty anchor point that may remain until the next restart matches nothing.
    let status = run("/sbin/pfctl", ["-a", PFConfEditor.anchorName, "-F", "all"])
    releasePF()
    exit(status)

default:
    log("unknown command: \(command)")
    exit(64)
}
