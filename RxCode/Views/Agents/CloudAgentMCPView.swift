import RxCodeCore
import SwiftUI

struct CloudAgentMCPView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var action = CloudProfileAction()
    @State private var connections: [CloudMCPConnection] = []
    @State private var grants: [CloudMCPGrantRow] = []
    @State private var loaded = false
    @State private var showConnect = false
    @State private var selected: CloudMCPConnection?

    let agent: CloudAgentContact
    let api: CloudAgentClient

    var body: some View {
        CloudProfileSheet(title: "MCP Connections", action: action) {
            Group {
                if !loaded {
                    ProgressView()
                } else if connections.isEmpty {
                    ContentUnavailableView("No MCP connections", systemImage: "powerplug")
                } else {
                    List(connections, id: \.id) { connection in
                        Button {
                            selected = connection
                        } label: {
                            LabeledContent(connection.label, value: isEnabled(connection.id) ? "Enabled" : "Disabled")
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem {
                    Button("Connect Server", systemImage: "plus") { showConnect = true }
                }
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

    private func isEnabled(_ connectionID: String) -> Bool {
        grants.first { $0.connection.id == connectionID }?.grant.enabled ?? false
    }

    private func load() async {
        do {
            async let connections = api.mcpConnections()
            async let grants = api.mcpGrants(agentId: agent.id)
            (self.connections, self.grants) = try await (connections, grants)
        } catch {
            if !Task.isCancelled { action.error = error.localizedDescription }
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
