import RxCodeCore
import SwiftUI

/// Chooses which agent the pet is. The agent supplies the pet's name, look,
/// model and personality; the classic pet keeps the look and model set here.
struct PetAgentPane: View {
    let controller: PetController
    @Environment(AppState.self) private var appState
    @State private var managingLooks = false
    @State private var editing: AgentProfile?

    private var activeAgentID: UUID? { controller.agentProfile(in: appState)?.id }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Choose the agent your pet is. Each agent picks its pet look in the Agents tab.")
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Manage Looks…") { managingLooks = true }
            }
            .padding()
            List {
                Section {
                    classicRow
                }
                Section {
                    if appState.agentProfiles.isEmpty {
                        Text("No agents yet. Create one in the Agents tab, then choose it here.")
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 6)
                    } else {
                        ForEach(appState.agentProfiles) { agent in agentRow(agent) }
                    }
                } header: {
                    Text("Agents")
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(isPresented: $managingLooks) {
            NavigationStack {
                PetLooksPane(controller: controller)
                    .navigationTitle("Pet Looks")
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) { Button("Done") { managingLooks = false } }
                    }
            }
            .frame(minWidth: 640, idealWidth: 720, maxWidth: .infinity,
                   minHeight: 520, idealHeight: 620, maxHeight: .infinity)
        }
        .sheet(item: $editing) { agent in AgentProfileEditor(profile: agent) }
    }

    private var classicRow: some View {
        HStack(spacing: 16) {
            PetSpriteView(character: controller.looks.selected.character, state: PetState(), size: 48, isAnimationActive: false)
                .frame(width: 48, height: 48)
            VStack(alignment: .leading, spacing: 2) {
                Text("Classic Pet")
                Text("Uses the look from Manage Looks and the model from General Agent.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            selectionControl(isActive: activeAgentID == nil) { controller.configuration.agentProfileId = nil }
        }
        .padding(.vertical, 6)
        .accessibilityIdentifier("pet-agent-classic")
    }

    private func agentRow(_ agent: AgentProfile) -> some View {
        HStack(spacing: 16) {
            AgentAvatarView(agent: agent, size: 48, animated: false, showsStatus: false)
            VStack(alignment: .leading, spacing: 2) {
                Text(agent.displayName)
                Text(detail(for: agent))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer()
            selectionControl(isActive: activeAgentID == agent.id) { controller.configuration.agentProfileId = agent.id }
            Menu {
                Button("Edit Agent…") { editing = agent }
            } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityLabel("Actions for \(agent.displayName)")
        }
        .padding(.vertical, 6)
        .accessibilityIdentifier("pet-agent-\(agent.id.uuidString)")
    }

    @ViewBuilder
    private func selectionControl(isActive: Bool, select: @escaping () -> Void) -> some View {
        if isActive {
            Label("Active", systemImage: "checkmark.circle.fill").foregroundStyle(.secondary)
        } else {
            Button("Use", action: select)
        }
    }

    private func detail(for agent: AgentProfile) -> String {
        let look = agent.petLookId.flatMap { id in controller.looks.looks.first { $0.id == id }?.name }
            ?? String(localized: "No look, shows the classic pet")
        return [appState.taskAgentLabel(agent.agent), look, agent.roleSummary]
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }
}
