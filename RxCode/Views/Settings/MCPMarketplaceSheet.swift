import SwiftUI
import RxCodeCore
import RxCodeChatKit

struct MCPMarketplaceSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    private let client = MCPMarketplaceClient()
    @State private var search = ""
    @State private var items: [MCPMarketplaceClient.Summary] = []
    @State private var selection: String?
    @State private var detail: MCPMarketplaceClient.Entry?
    @State private var nextCursor: String?
    @State private var catalogRevision = 0
    @State private var detailRevision = 0
    @State private var loadingCatalog = true
    @State private var loadingMore = false
    @State private var catalogError: String?
    @State private var detailError: String?
    @State private var installError: String?
    @State private var actionStatus: String?
    @State private var actionInProgress = false
    @State private var authenticationServer: MCPServerInfo?

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationTitle("MCP Marketplace")
                .navigationSplitViewColumnWidth(min: 270, ideal: 310, max: 380)
                .toolbar(removing: .sidebarToggle)
        } detail: {
            detailColumn
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                            .disabled(actionInProgress)
                    }
                }
        }
        .navigationSplitViewStyle(.balanced)
        .frame(minWidth: 800, idealWidth: 940, minHeight: 580, idealHeight: 650)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .disabled(actionInProgress)
        .interactiveDismissDisabled(actionInProgress)
        .overlay(alignment: .bottom) {
            if let actionStatus {
                Group {
                    if actionInProgress { ProgressView(actionStatus) }
                    else { Label(actionStatus, systemImage: "checkmark.circle.fill") }
                }
                .padding(14)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                .padding(18)
            }
        }
        .task(id: catalogRevision) {
            let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
            await loadCatalog(query: query)
        }
        .onChange(of: search) {
            catalogRevision += 1
        }
        .task(id: detailTaskID) { await loadDetail(selection) }
        .sheet(item: $authenticationServer) { server in
            MCPServerAuthenticationSheet(server: server, showAuthLater: true)
        }
        .alert("Couldn’t Install Server", isPresented: Binding(
            get: { installError != nil },
            set: { if !$0 { installError = nil } }
        )) {
            Button("OK", role: .cancel) { installError = nil }
        } message: {
            Text(verbatim: installError ?? "")
        }
    }

    private var detailTaskID: String { "\(selection ?? ""):\(detailRevision)" }

    private var sidebar: some View {
        VStack(spacing: 0) {
            TextField("Search MCP servers", text: $search)
                .textFieldStyle(.roundedBorder)
                .padding(12)
                .accessibilityIdentifier("mcpMarketplaceSearch")
            if loadingCatalog {
                ProgressView("Loading servers…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if items.isEmpty, let catalogError {
                loadError(catalogError) { catalogRevision += 1 }
            } else if items.isEmpty {
                ContentUnavailableView(search.isEmpty ? "No servers available" : "No matching servers",
                                       systemImage: "magnifyingglass")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(selection: $selection) {
                    ForEach(items) { item in
                        HStack(spacing: 10) {
                            MCPMarketplaceIcon(url: client.assetURL(item.iconUrl), isMCPRouter: item.slug == "mcprouter", size: 32)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(verbatim: item.title).font(.headline)
                                Text(verbatim: item.publisher ?? item.category)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                        }
                        .padding(.vertical, 5)
                        .tag(item.slug)
                    }
                    if let nextCursor {
                        Button(loadingMore ? "Loading…" : "Load More") {
                            let revision = catalogRevision
                            let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
                            Task { await loadMore(query: query, cursor: nextCursor, revision: revision) }
                        }
                        .disabled(loadingMore)
                    }
                    if let catalogError {
                        Text(verbatim: catalogError).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .listStyle(.sidebar)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var detailColumn: some View {
        if let detail, detail.slug == selection {
            entryView(detail)
        } else if selection == nil {
            ContentUnavailableView("Select an MCP server", systemImage: "server.rack",
                                   description: Text("Choose a server to view its details and install it."))
        } else if let detailError {
            loadError(detailError) { detailRevision += 1 }
        } else {
            ProgressView("Loading server details…")
        }
    }

    private func entryView(_ entry: MCPMarketplaceClient.Entry) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                MCPMarketplaceIcon(url: client.assetURL(entry.iconUrl), isMCPRouter: entry.slug == "mcprouter", size: 54)
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: entry.title).font(.title2.weight(.semibold))
                    Text(verbatim: [entry.publisher, entry.category].compactMap { $0 }.joined(separator: " · "))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if let installed = installedServer(for: entry) {
                    if installed.marketplace != nil, installed.status == .needsAuth {
                        Button("Authenticate…") { authenticationServer = installed }
                            .buttonStyle(.borderedProminent)
                    } else {
                        Label("Installed", systemImage: "checkmark.circle")
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Button("Install", systemImage: "arrow.down.circle") {
                        Task { await install(entry) }
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("installMCPMarketplaceServer")
                }
            }
            .padding(20)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    MarkdownContentView(text: entry.description, style: .rxCodeCompact)
                        .textSelection(.enabled)
                    LabeledContent("Transport", value: entry.transport.displayNameText)
                    if let endpoint = entry.config.url {
                        LabeledContent("Server URL") { Text(verbatim: endpoint).textSelection(.enabled) }
                    }
                    if let command = entry.config.command {
                        LabeledContent("Launch command") {
                            Text(verbatim: ([command] + (entry.config.args ?? [])).joined(separator: " "))
                                .font(.body.monospaced())
                                .textSelection(.enabled)
                        }
                    }
                    if entry.authType != "none" || !entry.fields.isEmpty {
                        LabeledContent("Authentication", value: entry.authType == "oauth" ? "OAuth" : "Credentials required")
                    }
                    HStack(spacing: 16) {
                        if let url = client.webURL(entry.homepageUrl) { Link("Website", destination: url) }
                        if let url = client.webURL(entry.documentationUrl) { Link("Documentation", destination: url) }
                        if let url = client.webURL(entry.repositoryUrl) { Link("Repository", destination: url) }
                    }
                    ForEach(Array(entry.screenshots.enumerated()), id: \.offset) { _, screenshot in
                        if let url = client.assetURL(screenshot.url) {
                            AsyncImage(url: url) { phase in
                                switch phase {
                                case .success(let image): image.resizable().scaledToFit()
                                case .empty: ProgressView()
                                default: Label("Screenshot unavailable", systemImage: "photo")
                                        .foregroundStyle(.secondary)
                                }
                            }
                            if let caption = screenshot.caption {
                                Text(verbatim: caption).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
            }
        }
    }

    private func loadError(_ message: String, retry: @escaping () -> Void) -> some View {
        ContentUnavailableView {
            Label("Couldn’t Load Marketplace", systemImage: "exclamationmark.triangle")
        } description: {
            Text(verbatim: message)
        } actions: {
            Button("Try Again", action: retry)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func loadCatalog(query: String) async {
        loadingCatalog = true
        loadingMore = false
        catalogError = nil
        nextCursor = nil
        do {
            if !query.isEmpty { try await Task.sleep(for: .milliseconds(300)) }
            let page = try await client.page(search: query)
            try Task.checkCancellation()
            items = page.items
            nextCursor = page.pagination.nextCursor
            if !items.contains(where: { $0.slug == selection }) { selection = items.first?.slug }
            loadingCatalog = false
        } catch {
            guard !Task.isCancelled else { return }
            items = []
            selection = nil
            catalogError = error.localizedDescription
            loadingCatalog = false
        }
    }

    private func loadMore(query: String, cursor: String, revision: Int) async {
        loadingMore = true
        catalogError = nil
        defer { if catalogRevision == revision { loadingMore = false } }
        do {
            let page = try await client.page(search: query, cursor: cursor)
            guard catalogRevision == revision else { return }
            let existing = Set(items.map(\.id))
            items.append(contentsOf: page.items.filter { !existing.contains($0.id) })
            nextCursor = page.pagination.nextCursor
        } catch {
            guard catalogRevision == revision else { return }
            catalogError = error.localizedDescription
        }
    }

    private func loadDetail(_ slug: String?) async {
        detail = nil
        detailError = nil
        guard let slug else { return }
        do {
            let result = try await client.detail(slug: slug)
            try Task.checkCancellation()
            detail = result
        } catch {
            guard !Task.isCancelled else { return }
            detailError = error.localizedDescription
        }
    }

    private func installedServer(for entry: MCPMarketplaceClient.Entry) -> MCPServerInfo? {
        appState.mcpServers.first {
            $0.marketplace?.slug == entry.slug || $0.name.caseInsensitiveCompare(entry.serverName) == .orderedSame
        }
    }

    private func install(_ entry: MCPMarketplaceClient.Entry) async {
        guard !actionInProgress else { return }
        actionInProgress = true
        actionStatus = "Installing \(entry.title)…"
        defer { actionInProgress = false }
        do {
            let record = try entry.record(client: client)
            try await appState.mcp.installMarketplaceServer(record, scope: entry.config.defaultScope ?? .user,
                                                           projectPath: appState.activeProjectPath)
            await appState.refreshMCPServers()
            let server = installedServer(for: entry)
            if let server, entry.authType == "oauth" || !entry.fields.isEmpty {
                await appState.probeMCPServer(info: server)
                authenticationServer = server
            } else if let server {
                await appState.probeMCPServer(info: server)
                if appState.mcpProbeResults[server.id]?.requiresAuthentication == true { authenticationServer = server }
            }
            actionStatus = "\(entry.title) installed"
            let status = actionStatus
            Task {
                try? await Task.sleep(for: .seconds(3))
                if !actionInProgress, actionStatus == status { actionStatus = nil }
            }
        } catch {
            actionStatus = nil
            installError = error.localizedDescription
        }
    }
}

struct MCPMarketplaceIcon: View {
    let url: URL?
    var isMCPRouter = false
    let size: CGFloat

    var body: some View {
        Group {
            if isMCPRouter {
                Image("MCPRouterIcon").resizable().scaledToFit()
            } else if let url {
                AsyncImage(url: url) { phase in
                    if let image = phase.image { image.resizable().scaledToFit() }
                    else { placeholder }
                }
            } else {
                placeholder
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size / 5))
        .accessibilityHidden(true)
    }

    private var placeholder: some View {
        Image(systemName: "server.rack")
            .font(.system(size: size / 2))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.quaternary)
    }
}

extension MCPServerInfo {
    var isMCPRouter: Bool {
        marketplace?.slug == "mcprouter" || URL(string: endpoint, encodingInvalidCharacters: false)?.host?.lowercased() == "mcprouter.app"
    }
}
