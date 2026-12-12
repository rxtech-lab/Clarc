import RxCodeCore
import SwiftUI

@Observable
final class CloudToolsModel {
    let api: CloudAgentClient
    let agent: CloudAgentContact
    let onUpdated: () async -> Void
    var builtIn: Bool
    var entries: [CloudMCPMarketplaceEntry] = []
    var connections: [CloudMCPConnection] = []
    var enabled = Set<String>()
    var loading = true
    var catalogError = false
    var accessError = false

    init(agent: CloudAgentContact, api: CloudAgentClient, onUpdated: @escaping () async -> Void) {
        self.agent = agent
        self.api = api
        self.onUpdated = onUpdated
        builtIn = agent.flowcyToolsEnabled ?? false
    }

    func load() async {
        loading = true
        defer { loading = false }
        async let catalog = api.mcpCatalog()
        async let accounts = api.mcpConnections()
        async let grants = api.mcpGrants(agentId: agent.id, includeDisabled: true)
        do {
            let (servers, rows) = try await (accounts, grants)
            connections = servers
            enabled = Set(rows.filter(\.grant.enabled).map(\.connection.id))
            accessError = false
        } catch {
            accessError = true
        }
        do {
            entries = try await catalog
            catalogError = false
        } catch {
            catalogError = true
        }
    }

    func saveAccess(_ allow: Bool, connection: CloudMCPConnection?) async throws {
        if let connection {
            try await api.setMCPGrant(agentId: agent.id, connectionId: connection.id, enabled: allow)
            if allow { enabled.insert(connection.id) } else { enabled.remove(connection.id) }
        } else {
            let updated = try await api.setFlowcyTools(agentId: agent.id, enabled: allow)
            builtIn = updated.flowcyToolsEnabled ?? allow
        }
        await onUpdated()
    }

    func didConnect(_ connection: CloudMCPConnection) {
        connections.removeAll { $0.marketplaceEntryId == connection.marketplaceEntryId }
        connections.insert(connection, at: 0)
    }
}

public struct CloudToolsMarketplace: View {
    private enum Selection: Hashable {
        case builtIn
        case server(String)
    }

    @State private var model: CloudToolsModel
    @State private var search = ""
    @State private var selection: Selection?
    @State private var revision = 0

    public init(agent: CloudAgentContact, api: CloudAgentClient, onUpdated: @escaping () async -> Void = {}) {
        _model = State(initialValue: CloudToolsModel(agent: agent, api: api, onUpdated: onUpdated))
    }

    private var matches: [Selection] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        func matches(_ fields: String?...) -> Bool {
            query.isEmpty || fields.contains { $0?.localizedCaseInsensitiveContains(query) == true }
        }
        var result: [Selection] = matches("Default Flowcy Tools") ? [.builtIn] : []
        guard !model.accessError else { return result }
        let connected = Set(model.connections.map(\.marketplaceEntryId))
        for item in model.connections {
            let entry = model.entries.first { $0.id == item.marketplaceEntryId }
            if matches(item.label, item.marketplaceTitle, item.marketplaceSlug, entry?.title, entry?.category,
                       entry?.publisher, entry?.shortDescription, entry?.slug) {
                result.append(.server(item.marketplaceEntryId))
            }
        }
        for item in model.entries where !connected.contains(item.id)
            && matches(item.title, item.category, item.publisher, item.shortDescription, item.slug) {
            result.append(.server(item.id))
        }
        return result
    }

    public var body: some View {
        let results = matches
        Group {
            #if os(macOS)
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    HStack {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("Search tools and servers", text: $search).textFieldStyle(.plain)
                        if !search.isEmpty {
                            Button("Clear", systemImage: "xmark.circle.fill") { search = "" }
                                .labelStyle(.iconOnly).buttonStyle(.borderless)
                        }
                    }
                    .padding(9)
                    .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 9))
                    .padding(12)
                    list(results).listStyle(.sidebar)
                }
                .frame(width: 260)
                Divider()
                Group {
                    if let selection { detail(selection).id(selection) }
                    else if model.loading { ProgressView() }
                    else { ContentUnavailableView.search(text: search) }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .onChange(of: results) {
                if selection.map(results.contains) != true { selection = results.first }
            }
            #else
            list(results)
                .searchable(text: $search, prompt: "Search tools and servers")
                .navigationDestination(item: $selection) { item in detail(item) }
                .navigationBarTitleDisplayMode(.inline)
                .sensoryFeedback(.selection, trigger: selection)
            #endif
        }
        .navigationTitle("Tools & MCP")
        .task(id: revision) {
            await model.load()
            #if os(macOS)
            selection = matches.first { $0 != .builtIn } ?? matches.first
            #endif
        }
    }

    @ViewBuilder
    private func list(_ results: [Selection]) -> some View {
        if model.loading {
            ProgressView("Loading tools…").frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if results.isEmpty && !model.catalogError && !model.accessError {
            ContentUnavailableView.search(text: search).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            let ids = Set(results)
            let connected = Set(model.connections.map(\.marketplaceEntryId))
            let connections = model.connections.filter { ids.contains(.server($0.marketplaceEntryId)) }
            let catalog = model.entries.filter { ids.contains(.server($0.id)) && !connected.contains($0.id) }
            #if os(macOS)
            let sidebarSelection = $selection
            #else
            let sidebarSelection: Binding<Selection?>? = nil
            #endif
            List(selection: sidebarSelection) {
                if ids.contains(.builtIn) {
                    Section(model.agent.name) {
                        row(.builtIn, title: "Flowcy Tools", subtitle: "Built-in", enabled: model.builtIn)
                    }
                }
                if !connections.isEmpty && !model.accessError {
                    Section("Connections") {
                        ForEach(connections) { server in
                            let entry = model.entries.first { $0.id == server.marketplaceEntryId }
                            row(.server(server.marketplaceEntryId), title: server.label,
                                subtitle: server.status == "connected" ? "\(server.discoveredTools.count) tools" : "Needs attention",
                                entry: entry, enabled: model.enabled.contains(server.id))
                        }
                    }
                }
                if model.accessError || model.catalogError {
                    Section {
                        Text(model.accessError ? "Couldn’t load connections." : "Marketplace unavailable.")
                        Button("Retry") { revision += 1 }
                    }
                }
                if !catalog.isEmpty {
                    Section("MCP Marketplace") {
                        ForEach(catalog) { item in
                            row(.server(item.id), title: item.title, subtitle: item.publisher ?? item.category ?? item.transport.uppercased(),
                                entry: item)
                        }
                    }
                }
            }
        }
    }

    private func row(_ item: Selection, title: String, subtitle: String, entry: CloudMCPMarketplaceEntry? = nil, enabled: Bool = false) -> some View {
        let content = HStack(spacing: 11) {
            CloudToolIcon(entry: entry, builtIn: item == .builtIn, size: 34)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline).lineLimit(1)
                Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            if enabled {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(ClaudeTheme.statusSuccess)
                    .accessibilityLabel("Enabled")
            }
            #if os(iOS)
            Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.tertiary)
            #endif
        }
        .padding(.vertical, 5)
        .contentShape(Rectangle())
        #if os(macOS)
        return content.tag(item)
        #else
        return Button { selection = item } label: { content }.buttonStyle(.plain)
        #endif
    }

    @ViewBuilder
    private func detail(_ selection: Selection) -> some View {
        switch selection {
        case .builtIn:
            CloudToolDetail(model: model, entry: nil, connection: nil)
        case .server(let id):
            CloudToolDetail(model: model, entry: model.entries.first { $0.id == id },
                            connection: model.connections.first { $0.marketplaceEntryId == id })
        }
    }
}

struct CloudToolIcon: View {
    let entry: CloudMCPMarketplaceEntry?
    let builtIn: Bool
    let size: CGFloat

    private var symbol: String {
        if builtIn { return "wrench.and.screwdriver.fill" }
        switch entry?.category {
        case "Productivity": return "doc.text"
        case "Design": return "paintpalette"
        case "Developer Tools": return "chevron.left.forwardslash.chevron.right"
        case "Communication": return "bubble.left.and.bubble.right"
        case "Cloud & Infra": return "cloud"
        case "Databases": return "cylinder.split.1x2"
        case "AI & Search": return "magnifyingglass"
        case "Analytics": return "chart.bar"
        default: return "server.rack"
        }
    }

    var body: some View {
        AsyncImage(url: entry?.iconURL) { image in
            image.resizable().scaledToFit()
        } placeholder: {
            Image(systemName: symbol)
                .font(.system(size: size * 0.48, weight: .medium))
                .foregroundStyle(ClaudeTheme.accentText)
        }
        .frame(width: size, height: size)
        .background(ClaudeTheme.accent.opacity(0.10))
        .clipShape(RoundedRectangle(cornerRadius: size * 0.26))
    }
}
