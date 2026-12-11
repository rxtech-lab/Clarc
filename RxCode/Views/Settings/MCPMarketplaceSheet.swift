import SwiftUI
import RxCodeCore
import RxCodeChatKit

struct MCPMarketplaceSheet: View {
    private enum DetailTab {
        case overview
        case connection
    }

    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    private let client = MCPMarketplaceClient()
    @State private var search = ""
    @State private var items: [MCPMarketplaceClient.Summary] = []
    @State private var selection: String?
    @State private var detail: MCPMarketplaceClient.Entry?
    @State private var detailTab: DetailTab = .overview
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
        VStack(spacing: 0) {
            sheetHeader
            Divider()
            HStack(spacing: 0) {
                sidebar
                    .frame(width: 238)
                Divider()
                detailColumn
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 760, idealWidth: 840, minHeight: 530, idealHeight: 580)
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
        .onChange(of: selection) { detailTab = .overview }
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

    private var sheetHeader: some View {
        HStack(spacing: 12) {
            Label("MCP Marketplace", systemImage: "storefront")
                .font(.system(size: 17, weight: .semibold))
                .labelStyle(.titleAndIcon)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            Button("Done") { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField("Search MCP servers", text: $search)
                    .textFieldStyle(.plain)
                    .accessibilityIdentifier("mcpMarketplaceSearch")
                if !search.isEmpty {
                    Button("Clear Search", systemImage: "xmark.circle.fill") { search = "" }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
            .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 8))
            .padding(12)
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
                            MCPMarketplaceIcon(url: client.assetURL(item.iconUrl), isMCPRouter: item.slug == "mcprouter", size: 30)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(verbatim: item.title).font(.headline)
                                Text(verbatim: item.publisher ?? item.category)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .padding(.vertical, 6)
                        .listRowSeparator(.hidden)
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
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.quaternary.opacity(0.22))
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
                MCPMarketplaceIcon(url: client.assetURL(entry.iconUrl), isMCPRouter: entry.slug == "mcprouter", size: 44)
                    .padding(8)
                    .background(.quaternary.opacity(0.50), in: RoundedRectangle(cornerRadius: 13))
                VStack(alignment: .leading, spacing: 5) {
                    Text(verbatim: entry.title)
                        .font(.system(size: 25, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                    Text(verbatim: [entry.publisher, entry.category].compactMap { $0 }.joined(separator: " · "))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 12)
                entryAction(entry)
            }
            .padding(.top, 24)
            .padding(.bottom, 18)
            .padding(.horizontal, 26)
            Picker("Server details", selection: $detailTab) {
                Text("Overview").tag(DetailTab.overview)
                Text("Connection").tag(DetailTab.connection)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 26)
            .padding(.bottom, 14)
            Divider()
            ScrollView {
                Group {
                    switch detailTab {
                    case .overview: overview(entry)
                    case .connection: connection(entry)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .padding(.horizontal, 26)
                .padding(.vertical, 22)
            }
            .id(detailTab)
        }
    }

    @ViewBuilder
    private func entryAction(_ entry: MCPMarketplaceClient.Entry) -> some View {
        if let installed = installedServer(for: entry) {
            if installed.marketplace != nil, installed.status == .needsAuth {
                Button("Authenticate…") { authenticationServer = installed }
                    .buttonStyle(.borderedProminent)
            } else {
                Label {
                    Text("Installed")
                } icon: {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(ClaudeTheme.statusSuccess)
                }
                .font(.subheadline.weight(.medium))
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.quaternary.opacity(0.55), in: Capsule())
            }
        } else {
            Button("Install", systemImage: "arrow.down.circle") {
                Task { await install(entry) }
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("installMCPMarketplaceServer")
        }
    }

    private func overview(_ entry: MCPMarketplaceClient.Entry) -> some View {
        let website = client.webURL(entry.homepageUrl)
        let documentation = client.webURL(entry.documentationUrl)
        let repository = client.webURL(entry.repositoryUrl)
        let screenshots = entry.screenshots.compactMap { screenshot in
            client.assetURL(screenshot.url).map { (url: $0, caption: screenshot.caption) }
        }
        return VStack(alignment: .leading, spacing: 22) {
            MarkdownContentView(text: entry.description, style: .rxCodeCompact)
                .textSelection(.enabled)
            if website != nil || documentation != nil || repository != nil {
                detailGroup("Resources") {
                    if let website {
                        resourceLink("Website", url: website, icon: "globe")
                    }
                    if let documentation {
                        if website != nil { Divider() }
                        resourceLink("Documentation", url: documentation, icon: "doc.text")
                    }
                    if let repository {
                        if website != nil || documentation != nil { Divider() }
                        resourceLink("Repository", url: repository, icon: "chevron.left.forwardslash.chevron.right")
                    }
                }
            }
            if !screenshots.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    sectionTitle("Screenshots")
                    ForEach(Array(screenshots.enumerated()), id: \.offset) { _, screenshot in
                        VStack(alignment: .leading, spacing: 6) {
                            AsyncImage(url: screenshot.url) { phase in
                                switch phase {
                                case .success(let image):
                                    image.resizable().scaledToFit()
                                        .clipShape(RoundedRectangle(cornerRadius: 10))
                                case .empty: ProgressView()
                                default:
                                    Label("Screenshot unavailable", systemImage: "photo")
                                        .foregroundStyle(.secondary)
                                }
                            }
                            if let caption = screenshot.caption {
                                Text(verbatim: caption).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
    }

    private func connection(_ entry: MCPMarketplaceClient.Entry) -> some View {
        detailGroup("Connection settings") {
            connectionRow("Transport") {
                Text(entry.transport.displayNameText)
            }
            if let endpoint = entry.config.url {
                Divider()
                connectionRow("Server URL") {
                    Text(verbatim: endpoint)
                        .font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled)
                }
            }
            if let command = entry.config.command {
                Divider()
                connectionRow("Launch command") {
                    Text(verbatim: ([command] + (entry.config.args ?? [])).joined(separator: " "))
                        .font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled)
                }
            }
            Divider()
            connectionRow("Authentication") {
                if entry.authType == "oauth" {
                    Text("OAuth")
                } else if entry.authType != "none" || !entry.fields.isEmpty {
                    Text("Credentials required")
                } else {
                    Text("None")
                }
            }
        }
    }

    private func sectionTitle(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.headline)
            .accessibilityAddTraits(.isHeader)
    }

    private func detailGroup<Content: View>(
        _ title: LocalizedStringKey,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle(title)
            VStack(spacing: 0, content: content)
                .padding(.horizontal, 14)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
                .overlay {
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(.quaternary, lineWidth: 1)
                        .allowsHitTesting(false)
                }
        }
    }

    private func resourceLink(_ title: LocalizedStringKey, url: URL, icon: String) -> some View {
        Link(destination: url) {
            HStack(spacing: 9) {
                Image(systemName: icon)
                    .foregroundStyle(.secondary)
                    .frame(width: 16)
                Text(title)
                    .fontWeight(.medium)
                    .foregroundStyle(.primary)
                Spacer()
                Image(systemName: "arrow.up.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 11)
            .contentShape(Rectangle())
        }
    }

    private func connectionRow<Content: View>(
        _ title: LocalizedStringKey,
        @ViewBuilder value: () -> Content
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title)
                .foregroundStyle(.secondary)
                .frame(width: 126, alignment: .leading)
            value()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 11)
        .accessibilityElement(children: .combine)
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
