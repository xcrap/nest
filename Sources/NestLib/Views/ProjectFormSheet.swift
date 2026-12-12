import SwiftUI

public enum ProjectFormMode: Identifiable {
    case add
    case edit(AppProject)

    public var id: String {
        switch self {
        case .add: return "add"
        case .edit(let project): return project.id
        }
    }
}

public struct ProjectFormSheet: View {
    @EnvironmentObject var store: SiteStore
    @EnvironmentObject var processController: ProcessController
    @Environment(\.dismiss) private var dismiss

    public let mode: ProjectFormMode

    @State private var name = ""
    @State private var hostname = ""
    @State private var localDomain = ""
    @State private var directory = ""
    @State private var port = ""
    @State private var command = ""
    @State private var errorMessage: String?
    @State private var suggestedPort: Int?
    @State private var portAction: PortAction?
    @FocusState private var focusedField: Field?

    private enum PortAction { case suggest, save }

    private enum Field: Hashable {
        case name
        case hostname
        case localDomain
        case directory
        case port
        case command
    }

    public init(mode: ProjectFormMode) {
        self.mode = mode
    }

    private var isEditing: Bool {
        if case .edit = mode { return true }
        return false
    }

    /// The project being edited; nil while adding, so no stored project is mistaken for it.
    private var editingID: String? {
        if case .edit(let project) = mode { return project.id }
        return nil
    }

    private var localDomainHelp: String {
        if let domain = NestValidation.normalizedLocalDomain(localDomain) {
            return "Caddy serves https://\(domain) and forwards it to the project's port."
        }
        return "Use a .test address to open this project over HTTPS."
    }

    private var linkedAddresses: [String] {
        guard let editingID else { return [] }
        return store.tunnelRoutes.filter { $0.linkedProjectID == editingID }.map {
            $0.active ? $0.publicHostname : "\($0.publicHostname) (disabled)"
        }.sorted()
    }

    private var canSave: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            !hostname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            !directory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            Int(port) != nil
    }

    public var body: some View {
        WorkspaceForm(
            title: isEditing ? "Edit Project" : "New Project",
            icon: "square.stack.3d.up",
            detail: "Projects keep running after you quit Nest.",
            actionTitle: isEditing ? "Save Changes" : "Add Project",
            canSave: canSave,
            error: errorMessage,
            pending: portAction == nil ? nil : "Checking ports…",
            suggestion: suggestedPort.map { "Use \($0)" },
            useSuggestion: {
                guard let suggestedPort else { return }
                port = String(suggestedPort)
                focusedField = .port
            },
            cancel: { portAction = nil; dismiss() },
            save: { portAction = .save }
        ) {
            HStack(spacing: 16) {
                WorkspaceFormField(title: "Name") {
                    WorkspaceFormInput(title: "Name", text: $name, prompt: "My App", focus: $focusedField, field: .name)
                }
                WorkspaceFormField(title: "Hostname") {
                    WorkspaceFormInput(title: "Hostname", text: $hostname, prompt: "app.example.com",
                                       focus: $focusedField, field: .hostname)
                }
            }

            WorkspaceFormField(title: "Local Domain", optional: true) {
                WorkspaceFormInput(title: "Local domain", text: $localDomain, prompt: "my-app",
                                   focus: $focusedField, field: .localDomain, suffix: ".test")
                    .accessibilityHint("Optional. The .test suffix is added automatically.")
                Text(localDomainHelp).font(.callout).foregroundStyle(Color.workspaceSecondary)
            }

            WorkspaceFormField(title: "Directory") {
                HStack(spacing: 10) {
                    WorkspaceFormInput(title: "Directory", text: $directory, prompt: "~/Code/my-app",
                                       focus: $focusedField, field: .directory)
                    Button("Browse…", systemImage: "folder", action: pickDirectory)
                        .buttonStyle(WorkspaceButtonStyle())
                        .accessibilityLabel("Browse for the project directory")
                }
            }

            HStack(spacing: 16) {
                WorkspaceFormField(title: "Port") {
                    HStack(spacing: 8) {
                        WorkspaceFormInput(title: "Port", text: $port, prompt: "3000", focus: $focusedField, field: .port)
                        Button("Suggest") { portAction = .suggest }
                            .buttonStyle(WorkspaceButtonStyle())
                            .help("Find an available port")
                            .accessibilityLabel("Suggest an available project port")
                    }
                }
                .frame(width: 174)
                WorkspaceFormField(title: "Command") {
                    WorkspaceFormInput(title: "Command", text: $command, prompt: "Leave blank for automatic detection",
                                       focus: $focusedField, field: .command)
                }
            }

            let addresses = linkedAddresses
            if !addresses.isEmpty {
                WorkspaceFormField(title: "Linked public addresses") {
                    Text(addresses.joined(separator: ", ")).textSelection(.enabled)
                        .accessibilityLabel("Linked public addresses. \(addresses.joined(separator: ", "))")
                    Text("Active tunnels follow changes to this project’s hostname and port.")
                        .font(.callout).foregroundStyle(Color.workspaceSecondary)
                }
            }
        }
        .onAppear {
            if case .edit(let project) = mode {
                name = project.name
                hostname = project.hostname
                localDomain = project.localDomain.map(NestValidation.siteDomainLabel) ?? ""
                directory = project.directory
                port = "\(project.port)"
                command = project.command
            }
            focusedField = .name
        }
        .onChange(of: port) {
            errorMessage = nil
            suggestedPort = nil
        }
        .task(id: portAction) {
            guard let portAction else { return }
            await checkPort(for: portAction)
        }
    }

    /// Suggestions are advisory. Save always takes a fresh snapshot, even after using a suggestion.
    private func checkPort(for action: PortAction) async {
        defer { portAction = nil }
        errorMessage = nil
        suggestedPort = nil
        let projects = store.appProjects
        let editingID = self.editingID
        let parsedPort = Int(port) ?? 0
        let review = AppSettings.reviewDirectory != nil
        do {
            let checked = await BlockingWork.run(qos: .userInitiated) {
                Result {
                    try ProjectPortChecker.check(port: parsedPort, projects: projects, editingID: editingID, listeners: { ports in
                        if review { return [:] }
                        return try PortInspector.checkedListeningSockets(ports: ports)
                    })
                }
            }
            guard !Task.isCancelled, portAction == action else { return }
            let result = try checked.get()
            guard store.appProjects == projects else {
                errorMessage = "Projects changed while Nest checked the port. Try again."
                return
            }
            if action == .suggest {
                if let suggestion = result.suggestion {
                    port = String(suggestion)
                    focusedField = .port
                } else {
                    errorMessage = "No available port found nearby. Try another range."
                }
            } else if let issue = result.issue {
                errorMessage = issue
                suggestedPort = result.suggestion
            } else {
                save(port: parsedPort)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func save(port parsedPort: Int) {
        let normalizedHostname = NestValidation.normalizedDomain(hostname)
        let localDomain = NestValidation.normalizedLocalDomain(self.localDomain)
        // Accept "~/…" as typed; services need the expanded path.
        let directory = (self.directory as NSString).expandingTildeInPath
        let candidate = AppProject(
            id: mode.id,
            name: name,
            hostname: normalizedHostname,
            directory: directory,
            port: parsedPort,
            command: command,
            localDomain: localDomain
        )

        let issues = NestValidation.projectIssues(candidate)
        guard issues.isEmpty else {
            errorMessage = issues.joined(separator: " ")
            return
        }

        let otherProjects = store.appProjects.filter { $0.id != editingID }
        if otherProjects.contains(where: { $0.hostname == normalizedHostname }) {
            errorMessage = "A project with hostname '\(normalizedHostname)' already exists."
            return
        }

        let conflicts = NestValidation.localDomainConflicts(candidate, sites: store.sites, otherProjects: otherProjects)
        guard conflicts.isEmpty else {
            errorMessage = conflicts.joined(separator: " ")
            return
        }

        switch mode {
        case .add:
            let added = store.addProject(
                name: name,
                hostname: normalizedHostname,
                directory: directory,
                port: parsedPort,
                command: command,
                localDomain: localDomain
            )
            guard store.project(id: added.id) != nil else {
                errorMessage = store.saveError(.projects) ?? store.saveError(.tunnelRoutes) ?? "Could not save the project."
                return
            }
        case .edit(var project):
            let previous = store.project(id: project.id) ?? project
            project.name = name
            project.hostname = normalizedHostname
            project.directory = directory
            project.port = parsedPort
            project.command = command
            project.localDomain = localDomain
            // Never restart onto a definition that did not reach disk: the next launch would load the old one.
            guard store.updateProject(project) else {
                errorMessage = store.saveError(.projects) ?? store.saveError(.tunnelRoutes) ?? "Could not save the project."
                return
            }
            // A running project keeps its old port/command until restarted; do it now so the
            // status and tunnel routes match what is actually serving.
            if let updated = store.project(id: project.id),
               processController.isProjectRunning(previous) || processController.hasProjectJob(previous),
               updated.port != previous.port || updated.command != previous.command || updated.directory != previous.directory {
                processController.restartProject(from: previous, to: updated)
            }
        }

        dismiss()
    }

    private func pickDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            directory = url.path
        }
    }
}
