import RxCodeCore
import RxCodeSync
import SwiftUI

/// `AgentEventsView` for one agent's page.
struct AgentEventsSheet: View {
    @Environment(\.dismiss) private var dismiss
    let agentID: UUID

    var body: some View {
        NavigationStack {
            AgentEventsView(agentID: agentID)
                .navigationTitle("Events")
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                }
        }
        .frame(minWidth: 500, idealWidth: 540, maxWidth: .infinity, minHeight: 460, maxHeight: .infinity)
    }
}

/// Every agent with the number of events it follows, for the Notifications sheet.
struct AgentEventsListView: View {
    @Environment(AppState.self) private var state

    var body: some View {
        Group {
            if state.agentProfiles.isEmpty {
                ContentUnavailableView(
                    "No Agents",
                    systemImage: "sparkles",
                    description: Text("Create an agent in the Agents tab to choose the events it follows.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Form {
                    ForEach(state.agentProfiles) { agent in
                        NavigationLink {
                            AgentEventsView(agentID: agent.id)
                                .navigationTitle(agent.displayName)
                        } label: {
                            HStack(spacing: 10) {
                                AgentAvatarView(agent: agent, activity: .idle, size: 26, animated: false, showsStatus: false)
                                Text(agent.displayName)
                                Spacer()
                                Text("\(state.followedEventCount(agent.id)) of \(state.agentHookCatalog.count)")
                                    .foregroundStyle(.secondary)
                                    .accessibilityLabel("Follows \(state.followedEventCount(agent.id)) of \(state.agentHookCatalog.count) events")
                            }
                        }
                    }
                }
                .formStyle(.grouped)
            }
        }
        .navigationTitle("Agent Events")
    }
}

/// The events RxCode offers, with a switch for each one the agent follows.
/// The agent changes the same choices when asked in its conversation.
struct AgentEventsView: View {
    @Environment(AppState.self) private var state
    let agentID: UUID
    @State private var error: String?

    var body: some View {
        Group {
            if let agent = state.agentProfile(id: agentID), !state.agentHookCatalog.isEmpty {
                Form {
                    Section {
                        ForEach(state.agentHookCatalog) { hook in
                            Toggle(isOn: binding(for: hook)) {
                                Label {
                                    Text(hook.title)
                                    Text(hook.summary)
                                } icon: {
                                    Image(systemName: hook.systemImage)
                                        .foregroundStyle(Color(hex: agent.colorHex))
                                        .frame(width: 20)
                                }
                            }
                            .accessibilityIdentifier("agent-event-\(hook.name)")
                        }
                    } footer: {
                        Text("\(agent.displayName) gets a message in its conversation when a selected event happens. You can also ask it to start or stop following one.")
                    }
                }
                .formStyle(.grouped)
            } else {
                ContentUnavailableView(
                    "No Events Available",
                    systemImage: "bell.slash",
                    description: Text("Events this agent can follow appear here.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .alert("Could Not Change Event", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) { error = nil }
        } message: { Text(error ?? "") }
    }

    private func binding(for hook: AgentHookInfo) -> Binding<Bool> {
        Binding(
            get: { state.isAgent(agentID, subscribedTo: hook.name) },
            set: { enabled in
                do { try state.setAgent(agentID, follows: hook.name, enabled) } catch { self.error = error.localizedDescription }
            }
        )
    }
}
