import SwiftUI

public struct DNSView: View {
    @EnvironmentObject private var store: SiteStore

    @Environment(\.workspaceLayout) private var layout
    @State private var searchText = ""
    @State private var filter = "All"
    @State private var records: [CloudflareDNSRecord] = []
    @State private var isLoading = false
    /// A reload asked for while one is in flight runs after it, so a list fetched before a
    /// create or delete never has the last word.
    @State private var reloadQueued = false
    @State private var isMutating = false
    @State private var loadError: String?
    @State private var errorMessage: String?
    /// The form that is still open for the record being added; nil once it is cancelled.
    @State private var addRequest: UUID?
    @State private var showAddSheet = false
    @State private var newSubdomain = ""
    @State private var addError: String?
    @State private var recordPendingDeletion: CloudflareDNSRecord?

    public init() {}

    public var body: some View {
        VStack(spacing: 0) {
            toolbar

            VStack(spacing: 0) {
                if !store.settings.cloudflareSettings.hasAPIConfiguration {
                    missingConfiguration
                } else if isLoading && records.isEmpty {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let loadError, records.isEmpty {
                    ContentUnavailableView {
                        Label("Could not load DNS routes", systemImage: "exclamationmark.icloud")
                    } description: {
                        Text(loadError).textSelection(.enabled)
                    } actions: {
                        Button("Retry") { reload() }
                    }
                } else if records.isEmpty {
                    emptyState
                } else {
                    if let loadError {
                        // The list below is from the last successful load; say so instead of failing silently.
                        Label("Could not refresh: \(loadError)", systemImage: "exclamationmark.triangle.fill")
                            .font(.callout)
                            .foregroundStyle(.orange)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, layout.inset)
                            .padding(.vertical, 8)
                        Divider()
                    }
                    let matches = filteredRecords
                    if matches.isEmpty {
                        if searchText.isEmpty {
                            ContentUnavailableView("No matching routes", systemImage: "icloud")
                        } else {
                            ContentUnavailableView.search(text: searchText)
                        }
                    } else {
                        WorkspaceColumns(primary: "Hostname", secondary: "Target", last: "")
                        ScrollView {
                            LazyVStack(spacing: 0) {
                                ForEach(matches) { record in
                                    DNSRouteRow(record: record) { recordPendingDeletion = record }
                                        .disabled(isMutating || isLoading)
                                }
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .sheet(isPresented: $showAddSheet) {
            DNSAddRecordSheet(
                subdomain: $newSubdomain,
                isSubmitting: isMutating,
                errorMessage: addError,
                onCancel: {
                    showAddSheet = false
                    newSubdomain = ""
                    addError = nil
                    addRequest = nil
                },
                onSave: { createRecord() }
            )
        }
        .alert("DNS Status", isPresented: .init(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("OK") { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
        .alert(
            "Delete DNS Route?",
            isPresented: .init(
                get: { recordPendingDeletion != nil },
                set: { if !$0 { recordPendingDeletion = nil } }
            ),
            actions: {
                Button("Delete", role: .destructive) {
                    if let recordPendingDeletion {
                        delete(recordPendingDeletion)
                    }
                    recordPendingDeletion = nil
                }
                Button("Cancel", role: .cancel) {
                    recordPendingDeletion = nil
                }
            },
            message: {
                if let recordPendingDeletion {
                    Text("Remove \(recordPendingDeletion.name) from Cloudflare.")
                }
            }
        )
        .onAppear(perform: reload)
    }

    private var filteredRecords: [CloudflareDNSRecord] {
        let term = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return records.filter { record in
            if filter != "All", record.proxied != (filter == "Proxied") { return false }
            return term.isEmpty || [record.name, record.content, record.type].contains { $0.localizedCaseInsensitiveContains(term) }
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private var toolbar: some View {
        let configured = store.settings.cloudflareSettings.hasAPIConfiguration
        return VStack(alignment: .leading, spacing: 0) {
            WorkspaceHeading(title: "DNS", summary: configured ? "\(records.count) route\(records.count == 1 ? "" : "s")" : "") {
                WorkspaceSearch(placeholder: "Search routes", text: $searchText)
                    .disabled(!configured)
                Button("Add Route", systemImage: "plus") { showAddSheet = true }
                    .buttonStyle(WorkspaceButtonStyle(primary: true))
                    .disabled(!configured || isLoading || isMutating)
                    .accessibilityLabel("Add DNS Route")
            }
            if configured {
                HStack {
                    WorkspaceTabs(options: ["All", "Proxied", "DNS only"], selection: $filter)
                    Spacer()
                    if isLoading {
                        ProgressView().controlSize(.small).accessibilityLabel("Loading DNS routes")
                    } else {
                        WorkspaceIconButton(title: "Refresh DNS routes", icon: "arrow.clockwise", action: reload)
                    }
                }
                .padding(.horizontal, layout.inset)
            }
        }
    }

    private var missingConfiguration: some View {
        ContentUnavailableView {
            Label("Connect Cloudflare", systemImage: "icloud")
        } description: {
            Text("Enter your API token, zone ID, account ID, tunnel ID and domain in Cloudflare under Settings.")
                .frame(maxWidth: 350)
        }
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("No DNS routes yet", systemImage: "globe")
        } actions: {
            Button("Add DNS Route") { showAddSheet = true }
                .buttonStyle(WorkspaceButtonStyle())
        }
    }

    private func reload() {
        guard store.settings.cloudflareSettings.hasAPIConfiguration else { return }
        if let directory = AppSettings.reviewDirectory {
            let url = URL(fileURLWithPath: directory).appendingPathComponent("dns.json")
            records = (try? JSONDecoder().decode([CloudflareDNSRecord].self, from: Data(contentsOf: url))) ?? []
            return
        }
        guard !isLoading else {
            reloadQueued = true
            return
        }
        isLoading = true
        reloadQueued = false
        Task {
            let result: Result<[CloudflareDNSRecord], Error>
            do {
                result = .success(try await CloudflareService.listDNSRecords(settings: store.settings.cloudflareSettings))
            } catch {
                result = .failure(error)
            }
            isLoading = false
            // This list predates a change made while it loaded; fetch again instead of showing it.
            if reloadQueued {
                reload()
                return
            }
            switch result {
            case .success(let loaded):
                records = loaded
                loadError = nil
            case .failure(let error):
                loadError = error.localizedDescription
            }
        }
    }

    /// One request at a time; failures stay in the sheet, where the user is looking.
    private func createRecord() {
        let subdomain = newSubdomain.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !subdomain.isEmpty, !isMutating, AppSettings.reviewDirectory == nil else { return }

        isMutating = true
        addError = nil
        let request = UUID()
        addRequest = request
        Task {
            defer { isMutating = false }
            do {
                try await CloudflareService.createDNSRecord(
                    subdomain: subdomain,
                    settings: store.settings.cloudflareSettings
                )
                // After a cancel, a form that is open now belongs to another record.
                if addRequest == request {
                    showAddSheet = false
                    newSubdomain = ""
                }
                reload()
            } catch {
                if addRequest == request { addError = error.localizedDescription }
            }
        }
    }

    private func delete(_ record: CloudflareDNSRecord) {
        guard !isMutating, AppSettings.reviewDirectory == nil else { return }
        isMutating = true
        Task {
            defer { isMutating = false }
            do {
                try await CloudflareService.deleteDNSRecord(
                    id: record.id,
                    settings: store.settings.cloudflareSettings
                )
                records.removeAll { $0.id == record.id }
                reload()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

// MARK: - DNS Route Row

private struct DNSRouteRow: View {
    let record: CloudflareDNSRecord
    let onDelete: () -> Void

    @Environment(\.workspaceLayout) private var layout

    var body: some View {
        WorkspaceRow {
            HStack(spacing: 12) {
                HStack(spacing: 12) {
                    Image(systemName: "globe")
                        .font(.system(size: 19))
                        .foregroundStyle(Color.workspaceAccent)
                        .frame(width: 26)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(record.name).font(.system(size: 14, weight: .semibold))
                        Text(record.type).font(.system(size: 12)).foregroundStyle(Color.workspaceSecondary)
                    }
                    .lineLimit(1).truncationMode(.middle).help(record.name)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                VStack(alignment: .leading, spacing: 5) {
                    Text(record.content)
                        .font(.system(size: 13))
                        .lineLimit(1).truncationMode(.middle).textSelection(.enabled).help(record.content)
                    Text(record.ttl == 1 ? "Automatic TTL" : "TTL \(record.ttl)s")
                        .font(.system(size: 12)).foregroundStyle(Color.workspaceSecondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 7) {
                    WorkspaceStatusDot(running: record.proxied)
                    Text(record.proxied ? "Proxied" : "DNS only")
                        .font(.system(size: 12)).foregroundStyle(Color.workspaceSecondary)
                }
                .frame(width: layout.actionsWidth, alignment: .leading)
                WorkspaceMenu(title: "Actions for \(record.name)") { actions }
                    .frame(width: layout.controlWidth, alignment: .trailing)
            }
        }
        .contextMenu { actions }
    }

    @ViewBuilder private var actions: some View {
        Button("Copy Hostname") { copy(record.name) }
        Button("Copy Target") { copy(record.content) }
        Divider()
        Button("Delete Route…", role: .destructive, action: onDelete)
            .disabled(AppSettings.reviewDirectory != nil)
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

private struct DNSAddRecordSheet: View {
    @Binding var subdomain: String
    let isSubmitting: Bool
    let errorMessage: String?
    let onCancel: () -> Void
    let onSave: () -> Void
    @FocusState private var focus: String?

    var body: some View {
        WorkspaceForm(
            title: "New DNS Route", icon: "icloud",
            detail: "Create a proxied CNAME pointing to the current Cloudflare tunnel.",
            actionTitle: "Add Route",
            canSave: !subdomain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && AppSettings.reviewDirectory == nil,
            error: errorMessage, pending: isSubmitting ? "Adding route…" : nil,
            cancel: onCancel, save: onSave
        ) {
            WorkspaceFormField(title: "Subdomain") {
                WorkspaceFormInput(title: "Subdomain", text: $subdomain, prompt: "mysite", focus: $focus, field: "subdomain")
            }
        }
        .onAppear { focus = "subdomain" }
    }
}
