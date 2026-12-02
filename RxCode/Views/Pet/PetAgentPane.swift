import RxCodeCore
import SwiftUI

/// Chooses which agent the pet is. The agent supplies the pet's name, look,
/// model and personality; the classic pet keeps the look and model set here.
struct PetAgentPane: View {
    let controller: PetController
    @Environment(AppState.self) private var appState
    @State private var managingLooks = false
    @State private var editing: AgentProfile?

    private let avatarSize: CGFloat = 44

    private var activeAgentID: UUID? { controller.agentProfile(in: appState)?.id }

    var body: some View {
        Form {
            Section {
                classicRow
            } header: {
                Text("Classic Pet")
            } footer: {
                Text("Uses the look from Manage Looks and the model from General Agent.")
                    .foregroundStyle(.secondary)
            }

            Section {
                if appState.agentProfiles.isEmpty {
                    ContentUnavailableView {
                        Label("No Agents Yet", systemImage: "person.crop.circle.badge.plus")
                    } description: {
                        Text("Create an agent in the Agents tab, then choose it here.")
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.vertical, 12)
                } else {
                    ForEach(appState.agentProfiles) { agent in agentRow(agent) }
                }
            } header: {
                HStack {
                    Text("Agents")
                    Spacer()
                    if !appState.agentProfiles.isEmpty {
                        Text("\(appState.agentProfiles.count)")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
            } footer: {
                Text("An agent gives the pet its name, model and personality. Each agent picks its pet look in the Agents tab.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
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

    // MARK: - Rows

    private var classicRow: some View {
        let isActive = activeAgentID == nil
        return HStack(spacing: 12) {
            selectableContent(isActive: isActive, title: "Classic Pet",
                              subtitle: controller.looks.selected.name) {
                ZStack {
                    Circle().fill(ClaudeTheme.surfaceSecondary)
                    Circle().strokeBorder(ClaudeTheme.border, lineWidth: 1)
                    PetSpriteView(character: controller.looks.selected.character, state: PetState(),
                                  size: avatarSize * 0.96, isAnimationActive: false)
                        .frame(width: avatarSize, height: avatarSize)
                        .clipShape(Circle())
                        .allowsHitTesting(false)
                }
                .frame(width: avatarSize, height: avatarSize)
            } select: {
                controller.configuration.agentProfileId = nil
            }
            Button("Manage Looks…") { managingLooks = true }
                .controlSize(.small)
        }
        .accessibilityIdentifier("pet-agent-classic")
    }

    private func agentRow(_ agent: AgentProfile) -> some View {
        HStack(spacing: 12) {
            selectableContent(isActive: activeAgentID == agent.id, title: agent.displayName,
                              subtitle: detail(for: agent)) {
                AgentAvatarView(agent: agent, size: avatarSize, animated: false, showsStatus: false)
            } select: {
                controller.configuration.agentProfileId = agent.id
            }
            Menu {
                Button("Use as Pet") { controller.configuration.agentProfileId = agent.id }
                    .disabled(activeAgentID == agent.id)
                Divider()
                Button("Edit Agent…") { editing = agent }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("More Actions")
            .accessibilityLabel("Actions for \(agent.displayName)")
        }
        .contextMenu {
            Button("Use as Pet") { controller.configuration.agentProfileId = agent.id }
                .disabled(activeAgentID == agent.id)
            Button("Edit Agent…") { editing = agent }
        }
        .accessibilityIdentifier("pet-agent-\(agent.id.uuidString)")
    }

    /// A full-width, clickable radio row: indicator, avatar, title and subtitle.
    private func selectableContent<Avatar: View>(
        isActive: Bool,
        title: String,
        subtitle: String,
        @ViewBuilder avatar: () -> Avatar,
        select: @escaping () -> Void
    ) -> some View {
        Button {
            guard !isActive else { return }
            withAnimation(.snappy(duration: 0.2)) { select() }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: isActive ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 16))
                    .foregroundStyle(isActive ? ClaudeTheme.accent : ClaudeTheme.textTertiary)
                    .contentTransition(.symbolEffect(.replace))
                avatar()
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(title)
                            .font(.system(size: ClaudeTheme.size(13), weight: .semibold))
                            .lineLimit(1)
                        if isActive {
                            Text("Active")
                                .font(.system(size: ClaudeTheme.size(10), weight: .semibold))
                                .foregroundStyle(ClaudeTheme.accent)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(ClaudeTheme.accentSubtle, in: Capsule())
                        }
                    }
                    Text(subtitle)
                        .font(.system(size: ClaudeTheme.size(11)))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isActive ? [.isSelected] : [])
        .accessibilityHint(isActive ? "" : "Makes this your pet")
    }

    private func detail(for agent: AgentProfile) -> String {
        let look = agent.petLookId.flatMap { id in controller.looks.looks.first { $0.id == id }?.name }
            ?? String(localized: "No look, shows the classic pet")
        return [appState.taskAgentLabel(agent.agent), look, agent.roleSummary]
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }
}
