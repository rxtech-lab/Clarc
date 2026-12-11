import RxCodeCore
import SwiftUI

struct AgentMCPServersSheet: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    let agentID: String

    var body: some View {
        NavigationStack {
            Form {
                AgentMCPServersSection(agentID: agentID)
            }
            .formStyle(.grouped)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle(title)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .frame(minWidth: 480, idealWidth: 540, minHeight: 340, idealHeight: 420)
    }
}

struct AgentMCPServersSection: View {
    @Environment(AppState.self) private var appState
    let agentID: String
    @State private var servers: [MCPServerRecord]?
    @State private var updating = Set<UUID>()
    @State private var error: String?

    var body: some View {
        Section("MCP Servers") {
            if let servers, !servers.isEmpty {
                ForEach(servers, id: \.stableID) { server in
                    if let id = server.stableID {
                        let available = server.isGloballyEnabled || server.projectOverrides.values.contains(.enabled)
                        Toggle(isOn: Binding(
                            get: { available && server.isEnabled(forAgent: agentID) },
                            set: { enabled in Task { await save(id, enabled: enabled) } }
                        )) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(server.name)
                                if !available {
                                    Text("Enable this server in Settings → MCP.")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .toggleStyle(.switch)
                        .disabled(!available || updating.contains(id))
                        .accessibilityIdentifier("agent-mcp-\(server.name)")
                    }
                }
            } else if servers == nil && error == nil {
                ProgressView()
                    .frame(maxWidth: .infinity, alignment: .center)
            } else {
                ContentUnavailableView("No MCP Servers", systemImage: "network",
                                       description: Text("Add a server in Settings → MCP."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task { await reload() }
        .alert("MCP Servers", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") { error = nil }
        } message: {
            Text(error ?? "")
        }
    }

    private func reload() async {
        do { servers = try await appState.mcp.globalRecords() }
        catch { self.error = error.localizedDescription }
    }

    private func save(_ serverID: UUID, enabled: Bool) async {
        guard updating.insert(serverID).inserted else { return }
        defer { updating.remove(serverID) }
        do {
            try await appState.mcp.setAgentEnabled(serverID: serverID, agentID: agentID, enabled: enabled)
            await reload()
            await appState.ideMCPServer.notifyToolsChanged()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
