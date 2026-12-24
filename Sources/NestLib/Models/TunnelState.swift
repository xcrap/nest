import CryptoKit
import Foundation

/// What the app and nestctl must remember about the tunnel between runs.
public struct TunnelState: Codable, Equatable, Sendable {
    /// The user stopped the connector. Later syncs still publish, but only Start runs it again.
    public var heldStopped = false
    /// Identifies the routes that were last published, without storing any credentials.
    public var publishedDigest: String?

    public init(heldStopped: Bool = false, publishedDigest: String? = nil) {
        self.heldStopped = heldStopped
        self.publishedDigest = publishedDigest
    }

    public static func digest(settings: CloudflareSettings, routes: [TunnelRoute], sites: [Site], projects: [AppProject]) -> String {
        let rendered = TunnelConfigRenderer(settings: settings).render(routes: routes, sites: sites, projects: projects)
        let content = [settings.accountId, settings.zoneId, settings.tunnelId, rendered].joined(separator: "\n")
        return SHA256.hash(data: Data(content.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static var file: URL {
        URL(fileURLWithPath: AppSettings.nestDataDirectory).appendingPathComponent("tunnel-state.json")
    }

    /// A missing or unreadable file only means nothing is remembered.
    public static func load() -> TunnelState {
        (try? JSONDecoder().decode(TunnelState.self, from: Data(contentsOf: file))) ?? TunnelState()
    }

    public func save() {
        try? FileManager.default.createDirectory(at: Self.file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(self).write(to: Self.file, options: .atomic)
    }
}
