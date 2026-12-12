import RxCodeCore
import SwiftUI

struct CloudAgentMCPView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var action = CloudProfileAction()
    @State private var connections: [CloudMCPConnection] = []
    @State private var grants: [CloudMCPGrantRow] = []
    @State private var loaded = false
    @State private var loadFailed = false
    @State private var showConnect = false
    @State private var selected: CloudMCPConnection?

    let agent: CloudAgentContact
    let api: CloudAgentClient

    var onUpdated: () async -> Void = {}
    @State private var toolsEnabled: Bool?

    var body: some View {
        CloudProfileSheet(title: "Tools & MCP", action: action) {
            VStack(alignment: .leading, spacing: 20) {
                CloudAgentSettingsHeader(agent: agent, api: api, subtitle: "Choose which tools this agent can use.")
                builtInTools
                HStack {
                    Text("MCP Connections").font(.title3.weight(.semibold))
                    Spacer()
                    Button("Connect Server", systemImage: "plus") { showConnect = true }
                        .buttonStyle(ClaudeAccentButtonStyle())
                }
                connectionList
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .padding(22)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .task { await load() }
        .sheet(isPresented: $showConnect) {
            CloudMCPConnectSheet(api: api, onConnected: load)
        }
        .sheet(item: $selected) { connection in
            CloudMCPGrantSheet(connection: connection, enabled: isEnabled(connection.id)) { enabled in
                try await api.setMCPGrant(agentId: agent.id, connectionId: connection.id, enabled: enabled)
                await load()
            }
        }
    }

    private var builtInTools: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle(isOn: Binding(
                get: { toolsEnabled ?? agent.flowcyToolsEnabled ?? false },
                set: { value in
                    action.perform("Updating tools…") {
                        let updated = try await api.setFlowcyTools(agentId: agent.id, enabled: value)
                        toolsEnabled = updated.flowcyToolsEnabled
                        await onUpdated()
                    }
                }
            )) {
                Label("Default Flowcy Tools", systemImage: "wrench.and.screwdriver")
                    .font(.headline)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .toggleStyle(.switch)
            .tint(ClaudeTheme.accent)
            Text("Allow this agent to send email, update tasks and manage GitHub work using your Flowcy account.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            NavigationLink {
                FlowcyToolsCatalogView(api: api)
            } label: {
                HStack {
                    Text("Browse Flowcy Tools")
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption)
                }
                .foregroundStyle(ClaudeTheme.accentText)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .cloudSettingsCard()
    }

    @ViewBuilder
    private var connectionList: some View {
        if loadFailed {
            ContentUnavailableView {
                Label("Connections unavailable", systemImage: "icloud.slash")
            } actions: {
                Button("Retry") { Task { await load() } }
            }
        } else if !loaded {
            ProgressView("Loading connections…")
        } else if connections.isEmpty {
            ContentUnavailableView("No MCP connections", systemImage: "powerplug",
                                   description: Text("Connect a server to give this agent access to more tools."))
        } else {
            ScrollView {
                LazyVStack(spacing: 10) {
                    ForEach(connections) { connection in
                        connectionRow(connection)
                    }
                }
            }
        }
    }

    private func connectionRow(_ connection: CloudMCPConnection) -> some View {
        let enabled = isEnabled(connection.id)
        let status = connection.status.replacingOccurrences(of: "_", with: " ").capitalized
        return Button {
            selected = connection
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "server.rack")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .frame(width: 38, height: 38)
                    .background(.secondary.opacity(0.09), in: RoundedRectangle(cornerRadius: 11))
                VStack(alignment: .leading, spacing: 5) {
                    Text(connection.label).font(.headline).lineLimit(2)
                    Text("\(status) · ^[\(connection.discoveredTools.count) tool](inflect: true)")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Label(enabled ? "Enabled" : "Disabled", systemImage: enabled ? "checkmark.circle.fill" : "minus.circle")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(enabled ? ClaudeTheme.statusSuccess : Color.secondary)
                    .fixedSize()
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
            }
            .cloudSettingsCard()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func isEnabled(_ connectionID: String) -> Bool {
        grants.first { $0.connection.id == connectionID }?.grant.enabled ?? false
    }

    private func load() async {
        loadFailed = false
        do {
            async let connections = api.mcpConnections()
            async let grants = api.mcpGrants(agentId: agent.id)
            (self.connections, self.grants) = try await (connections, grants)
        } catch {
            guard !Task.isCancelled else { return }
            loadFailed = true
            loaded = false
            return
        }
        loaded = true
    }
}

private struct CloudMCPConnectSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var action = CloudProfileAction()
    @State private var entries: [CloudMCPMarketplaceEntry] = []
    @State private var entryID = ""
    @State private var label = ""
    @State private var bearerToken = ""
    @State private var apiKey = ""

    let api: CloudAgentClient
    let onConnected: () async -> Void

    var body: some View {
        CloudProfileSheet(title: "Connect MCP Server", action: action) {
            Form {
                Picker("Server", selection: $entryID) {
                    Text("Select a server").tag("")
                    ForEach(entries, id: \.id) { entry in Text(entry.title).tag(entry.id) }
                }
                TextField("Connection label", text: $label)
                SecureField("Bearer token", text: $bearerToken)
                SecureField("API key", text: $apiKey)
            }
            .formStyle(.grouped)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Connect") {
                        action.perform("Connecting server…") {
                            _ = try await api.connectMCP(
                                marketplaceEntryId: entryID, label: cloudOptional(label),
                                bearerToken: cloudOptional(bearerToken), apiKey: cloudOptional(apiKey)
                            )
                            await onConnected()
                            dismiss()
                        }
                    }
                    .disabled(entryID.isEmpty)
                }
            }
        }
        .task {
            do { entries = try await api.mcpCatalog() }
            catch { if !Task.isCancelled { action.error = error.localizedDescription } }
        }
    }
}

private struct CloudMCPGrantSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var action = CloudProfileAction()
    @State private var enabled: Bool

    let connection: CloudMCPConnection
    let save: (Bool) async throws -> Void

    init(connection: CloudMCPConnection, enabled: Bool, save: @escaping (Bool) async throws -> Void) {
        self.connection = connection
        _enabled = State(initialValue: enabled)
        self.save = save
    }

    var body: some View {
        CloudProfileSheet(title: connection.label, action: action) {
            Form {
                LabeledContent("Connection status", value: connection.status.capitalized)
                Toggle("Allow this agent to use the server", isOn: $enabled)
            }
            .formStyle(.grouped)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        action.perform("Saving access…") {
                            try await save(enabled)
                            dismiss()
                        }
                    }
                }
            }
        }
    }
}
