import RxCodeChatKit
import AgentManagementUI
import RxAgentManagement
import RxCodeCore
import SwiftUI

/// The team page: every agent as an animated card, and the requests agents
/// sent each other.
struct AgentTeamOverview: View {
    @Environment(AppState.self) private var state
    @Environment(WindowState.self) private var window
    @Binding var sidebarVisible: Bool
    let onSelect: (UUID) -> Void
    let onNew: () -> Void
    let cloud: DesktopCloudAgentDirectory?
    let onNewCloud: () -> Void
    let onNewGroup: () -> Void
    let onSignIn: () -> Void
    let onSelectCloud: (CloudAgentContact) -> Void
    let cloudAgent: (CloudAgentContact, CloudAgentClient) -> CloudAgent
    let onRetryAvatar: (CloudAgentContact) -> Void
    let onSelectGroup: (CloudConversation) -> Void
    let localAgent: (AgentProfile) -> LocalAgent
    let groupActions: (CloudConversation) -> DesktopCloudGroupActions

    private let columns = [GridItem(.adaptive(minimum: 210, maximum: 280), spacing: 14)]

    private var showsEmptyTeam: Bool {
        guard state.agentProfiles.isEmpty else { return false }
        guard let cloud else { return true }
        return cloud.hasLoaded && cloud.error == nil && cloud.contacts.isEmpty && cloud.groups.isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            AgentPageHeader(sidebarVisible: $sidebarVisible) {
                Label("Team", systemImage: "person.3.sequence.fill")
                    .font(.system(size: ClaudeTheme.size(14), weight: .semibold))
                    .foregroundStyle(ClaudeTheme.textPrimary)
            } trailing: {
                if let cloud {
                    Button("New Group", systemImage: "person.2.badge.plus", action: onNewGroup)
                        .buttonStyle(.borderless)
                        .disabled(cloud.contacts.allSatisfy { $0.status == "archived" })
                    Menu {
                        Button("Cloud Agent", systemImage: "cloud", action: onNewCloud)
                        Button("Workspace Agent", systemImage: "desktopcomputer", action: onNew)
                    } label: {
                        Label("New Agent", systemImage: "plus")
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                } else {
                    Button("New Agent", systemImage: "plus", action: onNew)
                        .buttonStyle(.borderless)
                }
            }
            ClaudeThemeDivider()
            if showsEmptyTeam {
                ContentUnavailableView {
                    Label("No Agents Yet", systemImage: "person.3.sequence")
                } description: {
                    Text("Create an agent with its own appearance, instructions, memory, and schedules.")
                } actions: {
                    if cloud != nil {
                        Button("New Cloud Agent", action: onNewCloud)
                            .buttonStyle(.borderedProminent)
                        Button("New Workspace Agent", action: onNew)
                    } else {
                        Button("New Agent", action: onNew)
                            .buttonStyle(.borderedProminent)
                        Button("Sign In to Flowcy", action: onSignIn)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 26) {
                        LazyVGrid(columns: columns, alignment: .leading, spacing: 14) {
                            ForEach(state.agentProfiles) { agent in
                                let activity = state.agentActivity(agent.id)
                                let jobs = state.agentJobs(for: agent.id).filter(\.status.isActive).count
                                AgentCard(agent: localAgent(agent),
                                          summary: agent.roleSummary.isEmpty ? agent.tone.displayNameText : agent.roleSummary,
                                          identifier: "agent-card-\(agent.displayName)", tint: Color(hex: agent.colorHex),
                                          activity: activity, select: { onSelect(agent.id) }) {
                                    AgentActivityPill(activity: activity)
                                    if jobs > 0 { Label("\(jobs)", systemImage: "tray.full").font(.caption) }
                                }
                            }
                            if let cloud, let api = cloud.api {
                                ForEach(cloud.contacts) { contact in
                                    AgentCard(agent: cloudAgent(contact, api),
                                              summary: contact.bio ?? "", identifier: "cloud-agent-card-\(contact.name)",
                                              select: { onSelectCloud(contact) }) {
                                        DesktopCloudTag()
                                        if contact.avatarStatus == "failed" && contact.allows(.editAgent) {
                                            Button("Retry", systemImage: "arrow.clockwise") { onRetryAvatar(contact) }
                                                .buttonStyle(.borderless)
                                                .help(contact.avatarError ?? String(localized: "Retry portrait generation"))
                                        }
                                    }
                                }
                            }
                        }
                        if let cloud {
                            cloudGroups(cloud)
                            if !cloud.hasLoaded {
                                ProgressView("Loading Cloud Agents…")
                                    .controlSize(.small)
                            }
                            if let error = cloud.error {
                                HStack {
                                    Label(error, systemImage: "exclamationmark.icloud")
                                        .foregroundStyle(.secondary)
                                    Button("Retry") { Task { await cloud.refresh() } }
                                }
                            }
                        } else {
                            Button("Sign In to Flowcy", systemImage: "cloud", action: onSignIn)
                        }
                        if !state.agentProfiles.isEmpty { collaborationFeed }
                    }
                    .padding(22)
                    .frame(maxWidth: 1100, alignment: .leading)
                    .frame(maxWidth: .infinity)
                }
            }
        }
    }

    @ViewBuilder
    private func cloudGroups(_ cloud: DesktopCloudAgentDirectory) -> some View {
        if !cloud.groups.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Label("Groups", systemImage: "person.2")
                    .font(.system(size: ClaudeTheme.size(13), weight: .semibold))
                    .foregroundStyle(ClaudeTheme.textPrimary)
                ForEach(cloud.groups) { group in
                    Button { onSelectGroup(group) } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(group.desktopDisplayName)
                                    .font(.headline)
                                Text(group.members.filter { $0.memberType == "agent" }.map(\.name).joined(separator: ", "))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            DesktopCloudTag()
                            Image(systemName: "chevron.right")
                                .foregroundStyle(.secondary)
                        }
                        .padding(12)
                        .background(ClaudeTheme.surfacePrimary, in: .rect(cornerRadius: ClaudeTheme.cornerRadiusMedium))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .contextMenu { groupActions(group) }
                }
            }
        }
    }

    private var collaborationFeed: some View {
        let requests = state.agentCollaborations()
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Collaboration", systemImage: "bubble.left.and.bubble.right")
                    .font(.system(size: ClaudeTheme.size(13), weight: .semibold))
                    .foregroundStyle(ClaudeTheme.textPrimary)
                Spacer()
            }
            if requests.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(state.agentProfiles.count > 1
                        ? "No requests between agents yet."
                        : "Create a second agent so they can work together.")
                        .font(.system(size: ClaudeTheme.size(12), weight: .medium))
                        .foregroundStyle(ClaudeTheme.textSecondary)
                    Text("Agents ask teammates for help on their own when the work fits a teammate better. You can also ask in chat, for example “Ask Researcher to compare these options.”")
                        .font(.system(size: ClaudeTheme.size(12)))
                        .foregroundStyle(ClaudeTheme.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusMedium).fill(ClaudeTheme.surfacePrimary))
                .overlay(RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusMedium).strokeBorder(ClaudeTheme.borderSubtle))
            } else {
                VStack(spacing: 0) {
                    ForEach(requests.prefix(40)) { job in
                        AgentCollaborationRow(job: job) { open(job) }
                    }
                }
                .background(RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusMedium).fill(ClaudeTheme.surfacePrimary))
                .overlay(RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusMedium).strokeBorder(ClaudeTheme.borderSubtle))
            }
        }
    }

    /// Opens the teammate's reply thread, which also selects that agent.
    private func open(_ job: AgentJob) {
        if let session = job.sessionKey, let target = job.targetAgentId, state.agentProfile(id: target) != nil {
            let alreadyInProject = window.selectedProject?.id == target
            state.openAgentThread(state.resolveCurrentSessionId(session), in: window)
            // Switching projects is asynchronous; the hub follows the window
            // once it lands, so only select directly when no switch happens.
            if alreadyInProject { onSelect(target) }
        } else if state.agentProfile(id: job.agentId) != nil {
            onSelect(job.agentId)
        }
    }
}

private struct AgentCard<Footer: View>: View {
    let agent: any AgentInterface
    let summary: String
    let identifier: String
    var tint: Color = .accentColor
    var activity: AgentActivity = .idle
    let select: () -> Void
    @ViewBuilder let footer: () -> Footer
    @State private var hovering = false

    var body: some View {
        VStack(spacing: 10) {
            AgentEditAvatar(agent, size: 92, pose: activity.avatarPose, tint: tint, status: activity.avatarStatus)
                .padding(.top, 6)
            Button(action: select) {
                VStack(spacing: 3) {
                    Text(agent.name)
                        .font(.system(size: ClaudeTheme.size(14), weight: .semibold))
                        .foregroundStyle(ClaudeTheme.textPrimary)
                        .lineLimit(1)
                    Text(summary)
                        .font(.system(size: ClaudeTheme.size(11)))
                        .foregroundStyle(.secondary)
                        .lineLimit(2, reservesSpace: true)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
            }
            .help("Chat with \(agent.name)")
            .accessibilityIdentifier(identifier)
            HStack(spacing: 6) { footer() }
        }
        .buttonStyle(.plain)
        .padding(14)
        .frame(maxWidth: .infinity)
        .background(
            LinearGradient(colors: [tint.opacity(hovering ? 0.16 : 0.10), ClaudeTheme.surfacePrimary],
                           startPoint: .top, endPoint: .bottom),
            in: .rect(cornerRadius: ClaudeTheme.cornerRadiusLarge)
        )
        .overlay {
            RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusLarge)
                .strokeBorder(hovering ? tint.opacity(0.5) : ClaudeTheme.borderSubtle)
                .allowsHitTesting(false)
        }
        .onHover { hovering = $0 }
        .contextMenu { AgentActionList(agent) }
    }
}
