import SwiftUI

public enum SiteFormMode: Identifiable {
    case add
    case edit(Site)

    public var id: String {
        switch self {
        case .add: return "add"
        case .edit(let site): return site.id
        }
    }
}

public struct SiteFormSheet: View {
    @EnvironmentObject var store: SiteStore
    @Environment(\.dismiss) var dismiss

    public let mode: SiteFormMode
    /// A project folder to start from (dropped on the Sites list).
    private let initialFolder: URL?

    @State private var name = ""
    @State private var domain = ""
    @State private var rootPath = ""
    @State private var documentRoot = "public"
    @State private var errorMessage: String?

    private var isEditing: Bool {
        if case .edit = mode { return true }
        return false
    }

    public init(mode: SiteFormMode, folder: URL? = nil) {
        self.mode = mode
        self.initialFolder = folder
    }

    @FocusState private var focusedField: Field?
    private enum Field: Hashable { case name, domain, rootPath }
    private static let documentRoots = [(title: "public/", path: "public"), (title: "Project root", path: "."), (title: "web/", path: "web")]

    public var body: some View {
        WorkspaceForm(
            title: isEditing ? "Edit Site" : "New Site",
            icon: "globe",
            detail: isEditing ? "Changes to an enabled site apply to Caddy when you save." : "Choose the folder and local address for this PHP site.",
            actionTitle: isEditing ? "Save Changes" : "Add Site",
            canSave: !name.isEmpty && !domain.isEmpty && !rootPath.isEmpty,
            error: errorMessage,
            cancel: { dismiss() },
            save: save
        ) {
            WorkspaceFormField(title: "Name") {
                WorkspaceFormInput(title: "Name", text: $name, prompt: "My Project", focus: $focusedField, field: .name)
            }

            WorkspaceFormField(title: "Domain") {
                WorkspaceFormInput(title: "Domain", text: $domain, prompt: "mysite", focus: $focusedField,
                                   field: .domain, suffix: ".test")
                    .accessibilityHint("The .test suffix is added automatically.")
                if case .edit(let site) = mode,
                   NestValidation.normalizedDomain(domain, defaultTLD: "test") != site.domain {
                    let names = store.tunnelRoutes.filter { $0.followsSite(site.domain) }.map(\.publicHostname)
                    if !names.isEmpty {
                        Text("These routes will follow the new domain. \(names.joined(separator: ", "))")
                            .font(.callout).foregroundStyle(Color.workspaceSecondary).textSelection(.enabled)
                    }
                }
            }

            WorkspaceFormField(title: "Root Path") {
                HStack(spacing: 10) {
                    WorkspaceFormInput(title: "Root path", text: $rootPath, prompt: "/path/to/project",
                                       focus: $focusedField, field: .rootPath)
                    Button("Browse…", systemImage: "folder", action: pickDirectory)
                        .buttonStyle(WorkspaceButtonStyle())
                        .accessibilityLabel("Browse for the site folder")
                }
            }

            WorkspaceFormField(title: "Document Root") {
                WorkspaceTabs(options: Self.documentRoots.map(\.title), selection: Binding(
                    get: { Self.documentRoots.first { $0.path == documentRoot }?.title ?? "" },
                    set: { title in documentRoot = Self.documentRoots.first { $0.title == title }?.path ?? documentRoot }
                ))
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Document root")
            }
        }
        .onAppear {
            if case .edit(let site) = mode {
                name = site.name
                domain = NestValidation.siteDomainLabel(site.domain)
                rootPath = site.rootPath
                documentRoot = site.documentRoot
            } else if let initialFolder {
                applyFolder(initialFolder)
            }
            focusedField = .name
        }
    }

    /// Fills the root path and, for fields the user has not typed yet, a name and `.test`
    /// domain from the folder name and the document root from the folder's layout.
    private func applyFolder(_ url: URL) {
        rootPath = url.path
        let folderName = url.lastPathComponent
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            name = folderName
        }
        if domain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            domain = Self.domainLabel(fromFolderName: folderName)
        }
        if !isEditing {
            var isDirectory: ObjCBool = false
            let hasPublic = FileManager.default.fileExists(atPath: url.appendingPathComponent("public").path, isDirectory: &isDirectory)
                && isDirectory.boolValue
            documentRoot = hasPublic ? "public" : "."
        }
    }

    /// "My Project_v2" → "my-project-v2": lowercase DNS label characters, runs of anything
    /// else collapsed to a single hyphen.
    static func domainLabel(fromFolderName folderName: String) -> String {
        let slug = folderName.lowercased()
            .replacingOccurrences(of: "[^a-z0-9]+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return NestValidation.siteDomainLabel(NestValidation.normalizedDomain(slug, defaultTLD: "test"))
    }

    private func save() {
        errorMessage = nil
        let normalizedDomain = NestValidation.normalizedDomain(domain, defaultTLD: "test")
        let candidate = Site(
            name: name,
            domain: normalizedDomain,
            rootPath: NestValidation.expandedPath(rootPath),
            documentRoot: documentRoot
        )

        let issues = NestValidation.siteIssues(candidate)
        guard issues.isEmpty else {
            errorMessage = issues.joined(separator: " ")
            return
        }

        let duplicate = store.sites.contains {
            $0.domain == normalizedDomain && $0.id != mode.id
        }
        if duplicate {
            errorMessage = "A site with domain '\(normalizedDomain)' already exists."
            return
        }
        if let project = store.project(forLocalDomain: normalizedDomain) {
            errorMessage = "The project '\(project.name)' already uses \(normalizedDomain)."
            return
        }

        switch mode {
        case .add:
            let added = store.addSite(name: name, domain: normalizedDomain, rootPath: rootPath, documentRoot: documentRoot)
            guard store.sites.contains(where: { $0.id == added.id }) else {
                errorMessage = store.saveError(.sites) ?? store.saveError(.tunnelRoutes) ?? "The site could not be saved."
                return
            }
        case .edit(var site):
            site.name = name
            site.domain = normalizedDomain
            site.rootPath = NestValidation.expandedPath(rootPath)
            site.documentRoot = documentRoot
            guard store.updateSite(site) else {
                errorMessage = store.saveError(.sites) ?? store.saveError(.tunnelRoutes) ?? "The site could not be saved."
                return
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
            applyFolder(url)
        }
    }
}
