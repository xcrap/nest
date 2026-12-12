import SwiftUI

public struct ProjectsView: View {
    @EnvironmentObject var store: SiteStore
    @EnvironmentObject var processController: ProcessController

    private enum Sheet: Identifiable {
        case form(ProjectFormMode), log(AppProject), explain(String)

        var id: String {
            switch self {
            case .form(let mode): "form:" + mode.id
            case .log(let project): "log:" + project.id
            case .explain(let hostname): "explain:" + hostname
            }
        }
    }

    @State private var sheet: Sheet?
    @State private var searchText = ""
    @State private var filter = "All"
    @State private var sort = WorkspaceSort()
    @Environment(\.workspaceLayout) private var layout
    @State private var pendingDeletion: AppProject?
    @State private var deletionError: String?

    public init() {}

    private var filteredProjects: [AppProject] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return store.appProjects.filter { project in
            if filter != "All", processController.isProjectRunning(project) != (filter == "Running") { return false }
            return query.isEmpty || [project.name, project.hostname, project.localDomain ?? "", String(project.port), project.directory]
                .contains { $0.localizedCaseInsensitiveContains(query) }
        }.sorted { lhs, rhs in
            switch sort.field {
            case .name: sort.precedes(lhs.name, rhs.name)
            case .domain: sort.precedes(lhs.localDomain ?? lhs.hostname, rhs.localDomain ?? rhs.hostname)
            case .folder: sort.precedes(lhs.directory, rhs.directory)
            }
        }
    }

    public var body: some View {
        let projects = filteredProjects
        let publicAddresses = Dictionary(grouping: store.tunnelRoutes, by: \.linkedProjectID)
            .mapValues { Set($0.map(\.publicHostname)).sorted() }
        VStack(spacing: 0) {
            projectHeader

            VStack(spacing: 0) {
                if store.appProjects.isEmpty {
                    emptyState
                } else if projects.isEmpty {
                    if searchText.isEmpty {
                        ContentUnavailableView("No \(filter.lowercased()) projects", systemImage: "square.stack.3d.up")
                    } else {
                        ContentUnavailableView.search(text: searchText)
                    }
                } else {
                    WorkspaceColumns(primary: "Project", secondary: "Local domain", last: "Run",
                                     extra: layout.compact ? 22 : 106, sort: $sort)
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(projects) { project in
                                // Rows get plain values and are Equatable, so a status change
                                // re-renders only the rows whose values changed.
                                ProjectRow(
                                    project: project,
                                    isRunning: processController.isProjectRunning(project),
                                    hasJob: processController.hasProjectJob(project),
                                    publicAddresses: publicAddresses[project.id] ?? [],
                                    operation: processController.projectOperation(for: project.id),
                                    error: processController.projectError(for: project.id),
                                    onToggleRunning: { toggleRunning(project) },
                                    onEdit: { sheet = .form(.edit(project)) },
                                    onShowLog: { sheet = .log(project) },
                                    onDelete: { pendingDeletion = project },
                                    onExplain: { sheet = .explain($0) }
                                )
                                .equatable()
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            CaddyStatus()
        }
        .allowsHitTesting(sheet == nil)
        .sheet(item: $sheet) { item in
            switch item {
            case .form(let mode): ProjectFormSheet(mode: mode)
            case .log(let project): ProjectLogSheet(project: project)
            case .explain(let host): RouteExplanationView(hostname: host)
            }
        }
        .alert("Delete Project?", isPresented: .init(get: { pendingDeletion != nil }, set: { if !$0 { pendingDeletion = nil } })) {
            Button("Delete", role: .destructive) {
                if let project = pendingDeletion { delete(project) }
                pendingDeletion = nil
            }
            Button("Cancel", role: .cancel) { pendingDeletion = nil }
        } message: {
            Text(deletionMessage)
        }
        .alert("Could Not Delete Project", isPresented: .init(get: { deletionError != nil }, set: { if !$0 { deletionError = nil } })) {
            Button("OK") { deletionError = nil }
        } message: {
            Text(deletionError ?? "")
        }
        .onAppear(perform: refreshStatuses)
    }

    private var deletionMessage: String {
        guard let project = pendingDeletion else { return "" }
        var message = "Stop \(project.name) and remove it from Nest? Its files stay on disk."
        let addresses = store.tunnelRoutes.filter { $0.linkedProjectID == project.id }.map(\.publicHostname).sorted()
        if !addresses.isEmpty {
            message += "\n\nNest will disconnect and disable these tunnel routes. They may stay live until sync succeeds. DNS records stay in place.\n"
            message += addresses.joined(separator: "\n")
        }
        return message
    }

    /// Reads the live status at click time, not the value the row was rendered with.
    private func toggleRunning(_ project: AppProject) {
        if processController.isProjectRunning(project) || processController.hasProjectJob(project) {
            processController.stopProject(project)
        } else {
            processController.startProject(project)
        }
    }

    /// The record is removed only once its launch agent is gone; otherwise it would keep
    /// starting at login with no row left to stop it.
    private func delete(_ project: AppProject) {
        Task {
            if let error = await processController.stopProjectForDeletion(project) {
                deletionError = error
            } else if !store.deleteProject(id: project.id) {
                deletionError = store.saveError(.projects) ?? store.saveError(.tunnelRoutes) ?? "Could not remove the project."
            }
        }
    }

    private var projectHeader: some View {
        let count = store.appProjects.filter(processController.isProjectRunning).count
        return VStack(spacing: 0) {
            WorkspaceHeading(title: "Projects", summary: "\(count) of \(store.appProjects.count) running") {
                WorkspaceSearch(placeholder: "Search projects", text: $searchText)
                Button("Add Project", systemImage: "plus") { sheet = .form(.add) }
                    .buttonStyle(WorkspaceButtonStyle(primary: true))
                    .keyboardShortcut("n", modifiers: .command)
            }
            HStack(spacing: 12) {
                WorkspaceTabs(options: ["All", "Running", "Stopped"], selection: $filter)
                Spacer(minLength: 0)
                WorkspaceSortMenu(sort: $sort)
                Divider().frame(height: 16)
                WorkspaceIconButton(title: "Refresh status", icon: "arrow.clockwise", action: refreshStatuses)
            }
            .padding(.horizontal, layout.inset)
        }
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("No projects yet", systemImage: "square.stack.3d.up")
        } description: {
            Text("Add a local app to manage its port, domain and logs.")
        } actions: {
            Button("Add Project") { sheet = .form(.add) }
                .buttonStyle(WorkspaceButtonStyle())
        }
    }

    private func refreshStatuses() {
        processController.refreshProjectStatuses(store.appProjects)
    }
}

// MARK: - Project Row

private struct ProjectRow: View, Equatable {
    let project: AppProject
    let isRunning: Bool
    let hasJob: Bool
    let publicAddresses: [String]
    let operation: ProcessController.ProjectOperation?
    let error: String?
    let onToggleRunning: () -> Void
    let onEdit: () -> Void
    let onShowLog: () -> Void
    let onDelete: () -> Void
    let onExplain: (String) -> Void

    @Environment(\.openURL) private var openURL

    @Environment(\.workspaceLayout) private var layout

    /// The closures only capture `project`, so comparing the values is enough.
    static func == (lhs: ProjectRow, rhs: ProjectRow) -> Bool {
        lhs.project == rhs.project && lhs.isRunning == rhs.isRunning
            && lhs.hasJob == rhs.hasJob && lhs.publicAddresses == rhs.publicAddresses
            && lhs.operation == rhs.operation && lhs.error == rhs.error
    }

    private var isBusy: Bool {
        operation != nil
    }

    private var canStop: Bool { isRunning || hasJob }

    private var addresses: [String] {
        let local = project.localDomain.map { [$0] } ?? []
        return local + publicAddresses.filter { !local.contains($0) }
    }

    var body: some View {
        WorkspaceRow {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 12) {
                    WorkspaceIdentity(name: project.name, subtitle: WorkspaceFolder.label(for: project.directory), path: project.directory,
                                      documentRoot: (project.directory as NSString).appendingPathComponent("public"))
                    destination
                    actions
                    Button(canStop ? "Stop" : "Start", action: onToggleRunning)
                        .buttonStyle(WorkspaceButtonStyle())
                        .frame(width: layout.controlWidth, alignment: .trailing)
                        .disabled(isBusy || AppSettings.reviewDirectory != nil)
                        .accessibilityLabel("\(canStop ? "Stop" : "Start") \(project.name)")
                }
                if hasJob && !isRunning && !isBusy {
                    Text("The project is not ready. Stop removes its login job.")
                        .font(.callout).foregroundStyle(Color.workspaceSecondary).padding(.leading, 38)
                }
                if let error, !error.isEmpty {
                    Text(error).font(.callout).foregroundStyle(.red).textSelection(.enabled).padding(.leading, 38)
                }
            }
            .padding(.vertical, 10)
        }
        .contextMenu { projectMenu }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(project.name)
        .accessibilityValue(status)
    }

    private var destination: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let localURL = project.localURL, let local = project.localDomain {
                WorkspaceLink(domain: local) { openURL(localURL) }
                    .frame(height: 17)
            } else {
                Text(project.hostname).lineLimit(1).truncationMode(.middle)
            }
            Text("127.0.0.1:\(String(project.port))")
                .monospacedDigit().foregroundStyle(Color.workspaceSecondary)
                .font(.system(size: 12)).lineLimit(1)
        }
        .help("\(project.hostname)\n\(project.directory)")
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var status: String {
        operation?.label ?? (isRunning ? "Running" : hasJob ? "Not ready" : "Stopped")
    }

    private var actions: some View {
        HStack(spacing: layout.compact ? 2 : 6) {
            HStack(spacing: 8) {
                if isBusy {
                    ProgressView().controlSize(.small)
                } else {
                    WorkspaceStatusDot(running: isRunning)
                }
                if !layout.compact { Text(status).font(.system(size: 12)).foregroundStyle(Color.workspaceSecondary) }
            }
            .help(status)
            .accessibilityLabel(status)
            Spacer(minLength: 0)
            WorkspaceIconButton(title: "Show \(project.name) in Finder", icon: "folder") {
                NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: project.directory)
            }
            WorkspaceIconButton(title: "View logs for \(project.name)", icon: "doc.text", action: onShowLog)
                .disabled(isBusy)
            WorkspaceMenu(title: "Actions for \(project.name)") { projectMenu }
        }
        .frame(width: layout.actionsWidth + (layout.compact ? 22 : 106))
    }

    @ViewBuilder private var projectMenu: some View {
        if let localURL = project.localURL {
            Button("Open \(localURL.absoluteString)") { openURL(localURL) }
        }
        if addresses.count > 1 {
            Menu("Explain Route") {
                ForEach(addresses, id: \.self) { host in
                    Button(host) { onExplain(host) }
                }
            }
        } else {
            Button("Explain Route…") { onExplain(addresses.first ?? project.hostname) }
        }
        Divider()
        Button("Edit…", action: onEdit).disabled(isBusy)
        Button("View Logs", action: onShowLog).disabled(isBusy)
        Button(canStop ? "Stop" : "Start", action: onToggleRunning)
            .disabled(isBusy || AppSettings.reviewDirectory != nil)
        Divider()
        Button("Delete…", role: .destructive, action: onDelete).disabled(isBusy)
    }
}

// MARK: - Project Log Sheet

private struct ProjectLogSheet: View {
    let project: AppProject
    @Environment(\.dismiss) private var dismiss
    @StateObject private var log = LogTailModel()

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 6) {
                    Text(project.name).font(.system(size: 20, weight: .bold))
                    WorkspaceFilePath(path: project.logPath)
                }
                Spacer()
                Button("Close") { dismiss() }
                    .buttonStyle(WorkspaceButtonStyle())
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.bottom, 16)

            ZStack {
                LogTextView(model: log)
                    .opacity(log.status == .content ? 1 : 0)
                    .accessibilityHidden(log.status != .content)
                LogStatusPlaceholder(
                    status: log.status,
                    path: project.logPath,
                    emptyTitle: "No log output yet",
                    missingTitle: "No log output yet",
                    missingDetail: "The log file is created when the project first runs."
                )
            }
            .workspaceEditor()
        }
        .padding(24)
        .frame(minWidth: 720, minHeight: 420)
        .background(Color.workspaceSurface)
        .task(id: project.logPath) {
            log.follow(path: project.logPath)
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { return }
                log.refresh()
            }
        }
    }
}
