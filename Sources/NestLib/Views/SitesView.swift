import SwiftUI
import UniformTypeIdentifiers

public struct SitesView: View {
    @EnvironmentObject var store: SiteStore
    @EnvironmentObject var processController: ProcessController
    private enum Sheet: Identifiable {
        case add(URL?), edit(Site), explain(Site)

        var id: String {
            switch self {
            case .add: "add"
            case .edit(let site): "edit:" + site.id
            case .explain(let site): "explain:" + site.id
            }
        }
    }

    @State private var sheet: Sheet?
    @State private var searchText = ""
    @State private var showImportPicker = false
    @State private var showFolderImportPicker = false
    @State private var showExportPicker = false
    @State private var exportDocument: SiteExportDocument?
    @State private var importResult: ImportResult?
    @State private var isDropTargeted = false
    /// Looked up when the view appears rather than on every render.
    @State private var terminalName = "Terminal"
    @State private var editorApp: SiteActions.ExternalApp?

    public init() {}

    @State private var selection: String?
    @State private var sort = WorkspaceSort()
    @Environment(\.workspaceLayout) private var layout
    @State private var filter = "All"
    @State private var pendingDeletion: Site?
    @State private var siteError: String?
    @AppStorage("pinnedSites") private var pinnedSites = ""
    @AppStorage("recentSites") private var recentSites = ""

    private var pinned: Set<String> { Set(pinnedSites.split(separator: ",").map(String.init)) }
    private var recent: [String] { recentSites.split(separator: ",").map(String.init) }
    private var selectedSite: Site? { store.sites.first { $0.id == selection } }

    /// Computed once per body: the stored ID lists are parsed once and recency is a dictionary lookup.
    private func filteredSites(pinned: Set<String>, recent: [String]) -> [Site] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let recentRank = Dictionary(recent.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        var sites = store.sites.filter { site in
            (query.isEmpty || [site.name, site.domain, site.rootPath].contains { $0.localizedCaseInsensitiveContains(query) })
            && (filter != "Pinned" || pinned.contains(site.id))
            && (filter != "Recent" || recentRank[site.id] != nil)
        }.sorted { lhs, rhs in
            switch sort.field {
            case .name: sort.precedes(lhs.name, rhs.name)
            case .domain: sort.precedes(lhs.domain, rhs.domain)
            case .folder: sort.precedes(lhs.rootPath, rhs.rootPath)
            }
        }
        if filter == "Recent" { sites.sort { (recentRank[$0.id] ?? Int.max) < (recentRank[$1.id] ?? Int.max) } }
        else { sites = sites.filter { pinned.contains($0.id) } + sites.filter { !pinned.contains($0.id) } }
        return sites
    }

    public var body: some View {
        let pinned = self.pinned
        let visibleSites = filteredSites(pinned: pinned, recent: recent)
        VStack(spacing: 0) {
            WorkspaceHeading(title: "Sites", summary: "\(store.runningSites.count) of \(store.sites.count) enabled") {
                WorkspaceSearch(placeholder: "Search sites", text: $searchText)
                Button("Add Site", systemImage: "plus") { sheet = .add(nil) }
                    .buttonStyle(WorkspaceButtonStyle(primary: true))
                    .keyboardShortcut("n", modifiers: .command)
            }
            HStack(spacing: 12) {
                WorkspaceTabs(options: ["All", "Pinned", "Recent"], selection: $filter)
                Spacer(minLength: 0)
                if filter != "Recent" { WorkspaceSortMenu(sort: $sort) }
                if filter != "Recent" { Divider().frame(height: 16) }
                WorkspaceMenu(title: "Import or export sites") {
                    Button("Import Sites…") { showImportPicker = true }
                    Button("Import Parked Folder…") { showFolderImportPicker = true }
                    Button("Export Sites…") { prepareExport() }
                }
            }
            .padding(.horizontal, layout.inset)
            VStack(spacing: 0) {
                if store.sites.isEmpty {
                    ContentUnavailableView {
                        Label("No sites yet", systemImage: "globe")
                    } description: {
                        Text("Add a site, or drop a project folder here.")
                    } actions: {
                        Button("Add Site") { sheet = .add(nil) }.buttonStyle(WorkspaceButtonStyle())
                    }
                } else if visibleSites.isEmpty {
                    if !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        ContentUnavailableView.search(text: searchText)
                    } else if filter == "Pinned" {
                        ContentUnavailableView {
                            Label("No Pinned Sites", systemImage: "pin")
                        } description: {
                            Text("Pin a site with its pin button or from its context menu to keep it here.")
                        } actions: { Button("Show All Sites") { filter = "All" } }
                    } else {
                        ContentUnavailableView {
                            Label("No Recent Sites", systemImage: "clock")
                        } description: {
                            Text("Sites you open in the browser appear here.")
                        } actions: { Button("Show All Sites") { filter = "All" } }
                    }
                } else {
                    WorkspaceColumns(primary: "Site", secondary: "Local domain", folder: true, sort: filter == "Recent" ? nil : $sort)
                    List(visibleSites, selection: $selection) { site in
                        siteRow(site, pinned: pinned.contains(site.id))
                            // macOS keeps a selection gutter even with zero list row insets.
                            .padding(.horizontal, -8)
                            .listRowInsets(EdgeInsets())
                            .listRowSeparator(.hidden)
                            .tag(site.id)
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .alternatingRowBackgrounds(.disabled)
                    .contextMenu(forSelectionType: String.self) { ids in
                        if let site = store.sites.first(where: { ids.contains($0.id) }) {
                            siteActions(site)
                        }
                    } primaryAction: { ids in
                        if let site = store.sites.first(where: { ids.contains($0.id) }) { openSite(site) }
                    }
                    // Delete key / Edit → Delete, with the same confirmation as the menu item.
                    .onDeleteCommand {
                        if let site = selectedSite { pendingDeletion = site }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            CaddyStatus()
        }
        .background {
            // Keep the keyboard actions available without a second copy of the row toolbar.
            if let site = selectedSite, visibleSites.contains(where: { $0.id == site.id }) {
                HStack {
                    Button("Open") { openSite(site) }.keyboardShortcut("o", modifiers: .command)
                    Button("Finder") { SiteActions.reveal(site) }.keyboardShortcut("f", modifiers: [.command, .shift])
                    Button(terminalName) { SiteActions.terminal(site) }.keyboardShortcut("t", modifiers: [.command, .shift])
                    Button("Edit") { sheet = .edit(site) }.keyboardShortcut("e", modifiers: .command)
                }
                .frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard let folder = urls.first(where: \.hasDirectoryPath) ?? urls.first(where: isDirectory) else { return false }
            sheet = .add(folder)
            return true
        } isTargeted: { isDropTargeted = $0 }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(Color.accentColor, lineWidth: 3)
                    .padding(4)
                    .allowsHitTesting(false)
            }
        }
        .onAppear {
            terminalName = SiteActions.terminalApp?.name ?? "Terminal"
            editorApp = SiteActions.editorApp
        }
        .allowsHitTesting(sheet == nil)
        .sheet(item: $sheet) { item in
            switch item {
            case .add(let folder): SiteFormSheet(mode: .add, folder: folder)
            case .edit(let site): SiteFormSheet(mode: .edit(site))
            case .explain(let site): RouteExplanationView(hostname: site.domain)
            }
        }
        .fileImporter(isPresented: $showImportPicker, allowedContentTypes: [.json], onCompletion: handleImport)
        .fileImporter(isPresented: $showFolderImportPicker, allowedContentTypes: [.folder], onCompletion: handleParkedFolderImport)
        .fileExporter(isPresented: $showExportPicker, document: exportDocument, contentType: .json, defaultFilename: "nest-sites.json") { result in
            exportDocument = nil
            if case .failure(let error) = result { importResult = ImportResult(message: error.localizedDescription) }
        }
        .alert("Import / Export", isPresented: .init(get: { importResult != nil }, set: { if !$0 { importResult = nil } })) {
            Button("OK") { importResult = nil }
        } message: { Text(importResult?.message ?? "") }
        .alert("Delete Site?", isPresented: .init(get: { pendingDeletion != nil }, set: { if !$0 { pendingDeletion = nil } })) {
            Button("Delete", role: .destructive) {
                if let site = pendingDeletion, !store.deleteSite(id: site.id) {
                    siteError = store.saveError(.sites) ?? store.saveError(.tunnelRoutes) ?? "Could not delete \(site.name)."
                }
                pendingDeletion = nil
            }
            Button("Cancel", role: .cancel) { pendingDeletion = nil }
        } message: {
            let linked = store.tunnelRoutes.filter { $0.followsSite(pendingDeletion?.domain ?? "") }.map(\.publicHostname)
            Text("Remove \(pendingDeletion?.name ?? "this site") from Nest? Its files will stay on disk." +
                (linked.isEmpty ? "" : "\n\nNest will disconnect and disable \(linked.joined(separator: ", ")). Public routes may stay live until sync succeeds."))
        }
        .alert("Could Not Update Site", isPresented: .init(get: { siteError != nil }, set: { if !$0 { siteError = nil } })) {
            Button("OK") { siteError = nil }
        } message: { Text(siteError ?? "") }
    }

    private func siteRow(_ site: Site, pinned: Bool) -> some View {
        WorkspaceRow(singleLine: true) {
            HStack(spacing: 12) {
                WorkspaceIdentity(name: site.name, path: site.rootPath, documentRoot: site.resolvedDocumentRoot, pinned: pinned) {
                    togglePin(site)
                }
                WorkspaceLink(domain: site.domain) { openSite(site) }
                    .frame(maxWidth: .infinity, alignment: .leading)
                if !layout.compact { WorkspaceFolder(path: site.rootPath) }
                HStack(spacing: layout.compact ? 1 : 6) {
                    WorkspaceIconButton(title: "Show \(site.name) in Finder", icon: "folder") { SiteActions.reveal(site) }
                    WorkspaceIconButton(title: "Open \(site.name) in \(terminalName)", icon: "terminal") { SiteActions.terminal(site) }
                    WorkspaceMenu(title: "Actions for \(site.name)") { siteActions(site) }
                }
                .frame(width: layout.actionsWidth, alignment: .trailing)
                Toggle("Enable \(site.name)", isOn: Binding(
                    get: { site.status == .running }, set: { setEnabled(site, $0) }
                ))
                .labelsHidden().toggleStyle(.workspaceSwitch).controlSize(.small)
                .disabled(processController.caddyApplyState.isBusy || processController.isServiceBusy("FrankenPHP"))
                .frame(width: layout.controlWidth, alignment: .trailing)
            }
        }
    }

    @ViewBuilder
    private func siteActions(_ site: Site) -> some View {
        Button("Open in Browser") { openSite(site) }
        Button("Explain Route…") { sheet = .explain(site) }
        Button("Show in Finder") { SiteActions.reveal(site) }
        Button("Open in \(terminalName)") { SiteActions.terminal(site) }
        if let editorApp {
            Button("Open in \(editorApp.name)") { SiteActions.editor(site) }
        }
        Divider()
        Button("Edit…") { sheet = .edit(site) }
        Button(pinned.contains(site.id) ? "Unpin" : "Pin") { togglePin(site) }
        Button("Delete Site…", role: .destructive) { pendingDeletion = site }
    }

    /// The store refuses to run an invalid or duplicate site; say why instead of leaving the switch off silently.
    private func setEnabled(_ site: Site, _ enabled: Bool) {
        let issues = enabled ? store.runIssues(for: site) : []
        guard !store.setSiteStatus(id: site.id, status: enabled ? .running : .stopped) else { return }
        siteError = issues.isEmpty
            ? (store.saveError(.sites) ?? "Could not \(enabled ? "enable" : "disable") \(site.name).")
            : "\(site.name) cannot be enabled: \(issues.joined(separator: " "))"
    }
    /// Encode only when exporting, and surface failures instead of writing an empty file.
    private func prepareExport() {
        do {
            exportDocument = SiteExportDocument(data: try store.exportSites())
            showExportPicker = true
        } catch {
            importResult = ImportResult(message: "Could not export sites: \(error.localizedDescription)")
        }
    }

    private func isDirectory(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
    }

    private func togglePin(_ site: Site) {
        var ids = pinned
        if ids.contains(site.id) { ids.remove(site.id) } else { ids.insert(site.id) }
        pinnedSites = ids.sorted().joined(separator: ",")
    }
    private func openSite(_ site: Site) {
        recentSites = ([site.id] + recent.filter { $0 != site.id }).prefix(20).joined(separator: ",")
        SiteActions.open(site)
    }

    private func handleImport(_ result: Result<URL, Error>) {
        guard case .success(let url) = result else { return }
        // Nest is not sandboxed, so the URL is usually readable without a security scope.
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else {
            importResult = ImportResult(message: "Could not read file.")
            return
        }
        do {
            let (imported, errors) = try store.importLegacySites(from: data)
            var msg = "Imported \(imported.count) site(s)."
            if !errors.isEmpty {
                msg += "\n\(errors.count) skipped:\n" + errors.map(\.localizedDescription).joined(separator: "\n")
            }
            importResult = ImportResult(message: msg)
        } catch {
            importResult = ImportResult(message: error.localizedDescription)
        }
    }

    private func handleParkedFolderImport(_ result: Result<URL, Error>) {
        guard case .success(let url) = result else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        let summary = store.importParkedFolderSites(from: url)
        var message = "Imported \(summary.imported.count) site(s)."
        if !summary.skippedExistingDomains.isEmpty {
            message += "\nSkipped existing domains:\n" + summary.skippedExistingDomains.joined(separator: "\n")
        }
        if !summary.skippedInvalidFolders.isEmpty {
            message += "\nSkipped invalid folders:\n" + summary.skippedInvalidFolders.joined(separator: "\n")
        }
        importResult = ImportResult(message: message)
    }
}

public struct ImportResult {
    public let message: String
    public init(message: String) { self.message = message }
}

// MARK: - Export Document

public struct SiteExportDocument: FileDocument {
    public static var readableContentTypes = [UTType.json]
    public let data: Data
    public init(data: Data) { self.data = data }
    public init(configuration: ReadConfiguration) throws {
        self.data = configuration.file.regularFileContents ?? Data()
    }
    public func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
