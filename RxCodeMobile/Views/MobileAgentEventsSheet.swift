import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI

/// Every agent with the number of events it follows, for Notification Settings.
struct MobileAgentEventsListView: View {
    @EnvironmentObject private var state: MobileAppState

    @Environment(FlowcyAgentState.self) private var cloud

    var body: some View {
        let hooks = state.agentHub.hooks ?? []
        let local = state.isPaired && state.agentHub.hooks != nil && !state.agentHub.agents.isEmpty
        AgentEventDirectory(api: cloud.cloudTransport as? CloudAgentClient, hasLocalAgents: local) {
            ForEach(state.agentHub.agents) { agent in
                let followed = hooks.filter { agent.profile.hookSubscriptions.contains($0.name) }.count
                NavigationLink {
                    MobileAgentEventsView(agentID: agent.id)
                        .navigationTitle(agent.profile.displayName)
                } label: {
                    HStack(spacing: 12) {
                        MobileAgentAvatar(profile: agent.profile, agent: agent, state: state, size: 32)
                        Text(agent.profile.displayName)
                        Spacer()
                        Text("\(followed) of \(hooks.count)")
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Follows \(followed) of \(hooks.count) events")
                    }
                }
            }
        }
        .id(cloud.activeAccountID)
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// The events the paired Mac offers, with a switch for each one the agent
/// follows. The Mac owns the choice, so a switch settles once it confirms.
struct MobileAgentEventsView: View {
    @EnvironmentObject private var state: MobileAppState
    let agentID: UUID
    /// Switches the user moved, until the Mac's next update shows them.
    @State private var pending: [String: Bool] = [:]
    @State private var saving = false
    @State private var error: String?

    private var profile: AgentProfile? { state.agentHub.agent(id: agentID)?.profile }
    private var hooks: [AgentHookInfo] { state.agentHub.hooks ?? [] }

    var body: some View {
        Group {
            if let profile, !hooks.isEmpty {
                Form {
                    Section {
                        ForEach(hooks) { hook in
                            AgentEventToggle(name: hook.name, title: hook.title, summary: hook.summary,
                                             symbol: hook.systemImage, tint: Color(hex: profile.colorHex),
                                             enabled: binding(for: hook, profile: profile))
                        }
                    } footer: {
                        Text("\(profile.displayName) gets a message in its conversation when a selected event happens. You can also ask it to start or stop following one.")
                    }
                    .disabled(saving)
                }
            } else {
                ContentUnavailableView(
                    "No Events Available", systemImage: "bell.slash",
                    description: Text("Events this agent can follow appear here.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: profile?.hookSubscriptions) { _, _ in pending = [:] }
        .alert("Could Not Change Event", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) { error = nil }
        } message: { Text(error ?? "") }
        .overlay {
            if saving {
                ProgressView("Saving…")
                    .padding()
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            }
        }
    }

    private func binding(for hook: AgentHookInfo, profile: AgentProfile) -> Binding<Bool> {
        Binding(
            get: { pending[hook.name] ?? profile.hookSubscriptions.contains(hook.name) },
            set: { save(hook, enabled: $0) }
        )
    }

    private func save(_ hook: AgentHookInfo, enabled: Bool) {
        guard !saving else { return }
        MobileHaptics.buttonTap()
        pending[hook.name] = enabled
        saving = true
        Task {
            do {
                _ = try await state.performAgentRequest(
                    .init(operation: .setHookEnabled, agentID: agentID, enabled: enabled, hookName: hook.name)
                )
                MobileHaptics.connected()
            } catch {
                pending[hook.name] = nil
                self.error = error.localizedDescription
                MobileHaptics.connectionError()
            }
            saving = false
        }
    }
}
