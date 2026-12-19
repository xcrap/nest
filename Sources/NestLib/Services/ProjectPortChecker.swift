import Foundation

/// Checks a proposed port and nearby alternatives in one pass. Call off the main actor.
public struct ProjectPortChecker {
    public struct Result: Equatable, Sendable {
        public let issue: String?
        public let suggestion: Int?
    }

    static let reserved: [Int: String] = [
        80: "the HTTP redirect", 443: "the HTTPS redirect",
        8080: "Caddy HTTP", 8443: "Caddy HTTPS", 2019: "the Caddy admin API",
        3306: "MariaDB", PrerequisiteChecker.nestDNSPort: "dnsmasq"
    ]

    /// Also checked when starting legacy or restored records that never went through the form.
    static func launchIssue(port: Int) -> String? {
        if let issue = NestValidation.portIssues(port, field: "Project port").first { return issue }
        if let service = reserved[port] { return "Project port \(port) is reserved for \(service)." }
        return nil
    }

    static func launchIssue(for project: AppProject) -> String? {
        launchIssue(port: project.port) ?? NestValidation.commandPortIssue(project)
    }

    static func savedIssue(port: Int, projects: [AppProject], editingID: String?) -> String? {
        if let issue = launchIssue(port: port) { return issue }
        if let other = projects.first(where: { $0.id != editingID && $0.port == port }) {
            return "Port \(port) belongs to the project ‘\(other.name)’."
        }
        return nil
    }

    /// Only the saved project on its original port is eligible for the ownership exception.
    /// Check the old directory and label even if the user is changing the directory.
    public static func check(
        port: Int, projects: [AppProject], editingID: String? = nil,
        listeners: ([Int]) throws -> [Int: Set<Int32>] = { try PortInspector.checkedListeningSockets(ports: $0) },
        ownsListeners: (AppProject, Set<Int32>) -> Bool = { project, pids in
            let lifecycle = ProjectLifecycleService(listeners: { _ in Array(pids) })
            return lifecycle.state(ProjectLaunchPlanner.statusPlan(for: project)).running
        }
    ) throws -> Result {
        let taken = Set(projects.map(\.port)).union(reserved.keys)
        // Prefer a nearby port and also check a few common alternatives for busy ranges.
        let first = (1024..<65535).contains(port) ? port + 1 : 3000
        let nearby = (first...65535).lazy.filter { !taken.contains($0) }.prefix(16)
        let fallback = (3000...65535).lazy.filter { !taken.contains($0) && $0 != port }.prefix(8)
        let candidates = Array(nearby) + Array(fallback)
        let sockets = try listeners([port] + candidates)
        let suggestion = candidates.first { sockets[$0, default: []].isEmpty }

        if let issue = savedIssue(port: port, projects: projects, editingID: editingID) {
            return Result(issue: issue, suggestion: suggestion)
        }
        let pids = sockets[port, default: []]
        if !pids.isEmpty {
            let current = projects.first { $0.id == editingID && $0.port == port }
            guard let current, ownsListeners(current, pids) else {
                let ids = pids.sorted().map(String.init).joined(separator: ", ")
                return Result(issue: "Port \(port) is in use (PID \(ids)).", suggestion: suggestion)
            }
        }
        return Result(issue: nil, suggestion: suggestion)
    }
}
