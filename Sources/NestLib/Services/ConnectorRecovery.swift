import Foundation

/// Restore the exact previous job, including the executable and arguments. Restoring
/// the YAML alone is insufficient if the newly selected tunnel has a different name.
struct ConnectorRecovery: Sendable {
    let plist: Data?
    let running: Bool

    private static let label = ProcessController.cloudflaredLaunchAgentLabel
    private static var url: URL { URL(fileURLWithPath: LaunchAgentService.plistPath(for: label)) }

    static func capture() async throws -> Self {
        let snapshot = await BlockingWork.run { () -> Result<Self, Error> in
            Result {
                let inspection = SystemProcess.capture("/bin/launchctl",
                    arguments: ["print", LaunchAgentService.serviceTarget(for: label)], timeout: 3)
                guard inspection.status == 0 || inspection.output.contains("Could not find service") else {
                    throw ConfigurationFailure("Unable to check the previous connector. \(inspection.output)")
                }
                let running = inspection.status == 0 && inspection.output.contains("state = running")
                let plist = FileManager.default.fileExists(atPath: url.path) ? try Data(contentsOf: url) : nil
                guard !running || plist != nil else {
                    throw ConfigurationFailure("The running connector has no saved launch definition. Stop it before changing its configuration.")
                }
                return Self(plist: plist, running: running)
            }
        }
        return try snapshot.get()
    }

    func restore() async throws {
        let result = await BlockingWork.run { () -> Result<Void, Error> in
            Result {
                let stopped = LaunchAgentService.stop(label: Self.label)
                guard stopped.status == 0 else { throw ConfigurationFailure(stopped.output) }
                guard let plist else { return }
                try plist.write(to: Self.url, options: .atomic)
                guard running else { return }
                let restored = LaunchAgentService.bootstrap(label: Self.label, plistPath: Self.url.path,
                    launchctl: { SystemProcess.capture("/bin/launchctl", arguments: $0, timeout: 30) },
                    pause: Thread.sleep(forTimeInterval:))
                guard restored.status == 0 else {
                    // A failed bootstrap normally removes its new plist. Keep the prior definition.
                    try plist.write(to: Self.url, options: .atomic)
                    throw ConfigurationFailure(restored.output)
                }
            }
        }
        try result.get()
        if running { try await ProcessController.waitForConnector() }
    }
}
