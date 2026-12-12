import AgentManagementUI
import RxAgentManagement
import RxAuthSwift
import RxCodeChatKit
import RxCodeCore
import SwiftUI

struct AgentHubSidebar: View {
    @Environment(AppState.self) private var state
    @Binding var page: AgentHubPage
    let onNew: () -> Void
    let onNewCloud: () -> Void
    let onNewCloudGroup: () -> Void
    let onGroup: (ProjectGroup?) -> Void
    let localAgent: (AgentProfile) -> LocalAgent
    let onRemoteAccess: () -> Void
    let cloud: DesktopCloudAgentDirectory?
    let onSelectCloud: (CloudAgentContact) -> Void
    let cloudAgent: (CloudAgentContact, CloudAgentClient) -> CloudAgent
    let onRetryAvatar: (CloudAgentContact) -> Void
    let groupActions: (CloudConversation) -> DesktopCloudGroupActions

    private var cloudContacts: [CloudAgentContact] {
        cloud?.api == nil ? [] : (cloud?.contacts ?? [])
    }

    private var cloudGroups: [CloudConversation] {
        cloud?.api == nil ? [] : (cloud?.groups ?? [])
    }

    private var unmatchedCloudDirect: [CloudConversation] {
        guard let cloud, cloud.api != nil else { return [] }
        let matchedIDs = Set(cloud.contacts.compactMap { cloud.existingDirectConversation(for: $0)?.id })
        return cloud.directConversations.filter { !matchedIDs.contains($0.id) }
    }

    var body: some View {
        Group {
            if page == .conversations {
                conversationHistory
            } else {
                navigation
            }
        }
        .frame(maxHeight: .infinity)
        .background(ClaudeTheme.sidebarBackground)
    }

    private var navigation: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Agents")
                    .font(.system(size: ClaudeTheme.size(14), weight: .semibold))
                    .foregroundStyle(ClaudeTheme.textPrimary)
                Spacer()
                Menu {
                    if cloud != nil {
                        Button("Cloud Agent", systemImage: "cloud", action: onNewCloud)
                    }
                    Button("Local Agent", systemImage: "desktopcomputer", action: onNew)
                    Divider()
                    Button("New Group", systemImage: "person.2.badge.plus") {
                        if cloud != nil { onNewCloudGroup() } else { onGroup(nil) }
                    }
                    .accessibilityIdentifier("agents-new-group")
                    if cloud != nil && !state.projects.isEmpty {
                        Button("New Project Group", systemImage: "folder.badge.plus") { onGroup(nil) }
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: ClaudeTheme.size(13), weight: .medium))
                        .foregroundStyle(ClaudeTheme.textSecondary)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("New Agent or Group")
                .accessibilityLabel("New Agent or Group")
                .accessibilityIdentifier("agents-add-menu")
            }
            .padding(.horizontal, 14)
            .frame(height: AgentHubLayout.headerHeight)

            ClaudeThemeDivider()

            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    navigationRow(.team, title: "Team", systemImage: "person.3.sequence.fill", badge: activeCollaborations)

                    sectionHeader("Agents")
                    if state.agentProfiles.isEmpty && cloudContacts.isEmpty && unmatchedCloudDirect.isEmpty {
                        Button(action: onNew) {
                            Label("Create your first agent", systemImage: "plus.circle")
                                .font(.system(size: ClaudeTheme.size(12)))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 8)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(ClaudeTheme.accent)
                    }
                    ForEach(state.agentProfiles) { agent in
                        agentRow(agent)
                    }
                    if let api = cloud?.api {
                        ForEach(cloudContacts) { contact in
                            cloudAgentRow(contact, api: api)
                        }
                    }
                    ForEach(unmatchedCloudDirect) { conversation in
                        cloudConversationRow(conversation, systemImage: "bubble.left")
                    }

                    let projectGroups = state.localGroups + state.cloudGroups
                    if !cloudGroups.isEmpty || !projectGroups.isEmpty {
                        sectionHeader("Groups")
                        ForEach(projectGroups) { group in
                            Button { onGroup(group) } label: {
                                rowLabel(title: LocalizedStringKey(group.title), systemImage: "person.2.fill", badge: 0, selected: false)
                            }
                            .buttonStyle(.plain)
                            .help(state.projects.first { $0.id == group.projectID }?.name ?? group.title)
                            .accessibilityIdentifier("agents-project-group-\(group.id)")
                        }
                        ForEach(cloudGroups) { conversation in
                            cloudGroupRow(conversation)
                        }
                    }

                    sectionHeader("Workspace")
                    navigationRow(.schedules, title: "Workspace Schedules", systemImage: "calendar.badge.clock", badge: 0)
                    Button(action: onRemoteAccess) {
                        rowLabel(title: "Remote Access", systemImage: "iphone.and.arrow.forward", badge: 0, selected: false)
                    }
                    .buttonStyle(.plain)
                }
                .padding(8)
            }
        }
    }

    private func cloudAgentRow(_ contact: CloudAgentContact, api: CloudAgentClient) -> some View {
        profileRow(cloudAgent(contact, api),
                          subtitle: cloudSubtitle(contact), selected: isSelected(cloudContact: contact),
                          identifier: "cloud-agent-profile-\(contact.name)", select: { onSelectCloud(contact) }) {
            DesktopCloudTag()
        } extraActions: {
            if contact.avatarStatus == "failed" && contact.allows(.editAgent) {
                Button("Retry Portrait") { onRetryAvatar(contact) }
            }
        }
    }

    private func profileRow<Tag: View, Extra: View>(
        _ agent: any AgentInterface, subtitle: String?, selected: Bool, identifier: String,
        activity: AgentActivity = .idle, tint: Color? = nil, jobs: Int = 0,
        select: @escaping () -> Void, @ViewBuilder tag: () -> Tag, @ViewBuilder extraActions: () -> Extra
    ) -> some View {
        Button(action: select) {
            HStack(spacing: 10) {
                AgentManagementUI.AgentAvatarView(
                    avatar: agent.avatar, activity: activity.avatarPose, size: 34, tint: tint ?? ClaudeTheme.accent,
                    animated: selected || activity != .idle, status: activity.avatarStatus
                )
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(agent.name)
                            .font(.system(size: ClaudeTheme.size(13), weight: .medium))
                            .foregroundStyle(ClaudeTheme.textPrimary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        tag()
                    }
                    HStack(spacing: 6) {
                        if let subtitle {
                            Text(subtitle)
                                .font(.system(size: ClaudeTheme.size(11)))
                                .foregroundStyle(activity == .idle ? ClaudeTheme.textTertiary : ClaudeTheme.textSecondary)
                                .lineLimit(1)
                        }
                        if jobs > 0 {
                            Spacer(minLength: 4)
                            countBadge(jobs)
                        }
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusSmall).fill(selected ? ClaudeTheme.sidebarItemSelected : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(identifier)
        .contextMenu {
            AgentActionList(agent)
            extraActions()
        }
    }

    private func cloudGroupRow(_ conversation: CloudConversation) -> some View {
        let target = AgentHubPage.cloudConversation(conversation.id)
        let selected = page == target
        let memberNames = conversation.members
            .filter { $0.memberType == "agent" }
            .map(\.name)
            .joined(separator: ", ")
        return Button { page = target } label: {
            HStack(spacing: 10) {
                ZStack {
                    Circle().fill(ClaudeTheme.accent.opacity(0.13))
                    Image(systemName: "person.2.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(ClaudeTheme.accentText)
                }
                .frame(width: 34, height: 34)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(conversation.desktopDisplayName)
                            .font(.system(size: ClaudeTheme.size(13), weight: .medium))
                            .foregroundStyle(ClaudeTheme.textPrimary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        DesktopCloudTag()
                    }
                    if !memberNames.isEmpty {
                        Text(memberNames)
                            .font(.system(size: ClaudeTheme.size(11)))
                            .foregroundStyle(ClaudeTheme.textTertiary)
                            .lineLimit(1)
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusSmall).fill(selected ? ClaudeTheme.sidebarItemSelected : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu { groupActions(conversation) }
    }

    private func cloudConversationRow(_ conversation: CloudConversation, systemImage: String) -> some View {
        let target = AgentHubPage.cloudConversation(conversation.id)
        let selected = page == target
        return Button { page = target } label: {
            HStack(spacing: 10) {
                ZStack {
                    Circle().fill(ClaudeTheme.accent.opacity(0.13))
                    Image(systemName: systemImage)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(ClaudeTheme.accentText)
                }
                .frame(width: 34, height: 34)
                Text(conversation.desktopDisplayName)
                    .font(.system(size: ClaudeTheme.size(13), weight: .medium))
                    .foregroundStyle(ClaudeTheme.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                DesktopCloudTag()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusSmall).fill(selected ? ClaudeTheme.sidebarItemSelected : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func isSelected(cloudContact contact: CloudAgentContact) -> Bool {
        guard case .cloudConversation(let id) = page else { return false }
        if let direct = cloud?.existingDirectConversation(for: contact) {
            return direct.id == id
        }
        return contact.directConversationId == id
    }

    private func cloudSubtitle(_ contact: CloudAgentContact) -> String? {
        if let bio = contact.bio?.trimmingCharacters(in: .whitespacesAndNewlines), !bio.isEmpty {
            return bio
        }
        if contact.status == "archived" {
            return String(localized: "Archived")
        }
        return nil
    }

    private var conversationHistory: some View {
        VStack(spacing: 0) {
            HStack {
                Button { page = .team } label: {
                    Label("Agents", systemImage: "chevron.left")
                }
                .accessibilityIdentifier("agents-back-to-team")
                Spacer()
                AgentWorkspaceNewChatButton()
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 14)
            .frame(height: AgentHubLayout.headerHeight)
            ClaudeThemeDivider()
            HistoryListView(opensInAgents: true)
                .scrollContentBackground(.hidden)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("agents-conversation-history")
        }
    }

    private var activeCollaborations: Int {
        state.agentCollaborations().filter(\.status.isActive).count
    }

    private func sectionHeader(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.system(size: ClaudeTheme.size(11), weight: .semibold))
            .foregroundStyle(ClaudeTheme.textTertiary)
            .textCase(.uppercase)
            .padding(.horizontal, 10)
            .padding(.top, 14)
            .padding(.bottom, 4)
    }

    private func navigationRow(_ target: AgentHubPage, title: LocalizedStringKey, systemImage: String, badge: Int) -> some View {
        Button { page = target } label: {
            rowLabel(title: title, systemImage: systemImage, badge: badge, selected: page == target)
        }
        .buttonStyle(.plain)
    }

    private func rowLabel(title: LocalizedStringKey, systemImage: String, badge: Int, selected: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: systemImage)
                .font(.system(size: ClaudeTheme.size(13)))
                .foregroundStyle(selected ? ClaudeTheme.accent : ClaudeTheme.textSecondary)
                .frame(width: 22)
            Text(title)
                .font(.system(size: ClaudeTheme.size(13)))
                .foregroundStyle(ClaudeTheme.textPrimary)
            Spacer()
            if badge > 0 { countBadge(badge) }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusSmall).fill(selected ? ClaudeTheme.sidebarItemSelected : .clear))
        .contentShape(Rectangle())
    }

    private func agentRow(_ agent: AgentProfile) -> some View {
        let activity = state.agentActivity(agent.id)
        return profileRow(localAgent(agent), subtitle: subtitle(agent, activity: activity),
                          selected: page == .agent(agent.id), identifier: "agent-profile-\(agent.displayName)",
                          activity: activity, tint: Color(hex: agent.colorHex),
                          jobs: state.agentJobs(for: agent.id).filter(\.status.isActive).count,
                          select: { page = .agent(agent.id) }) {
            DesktopLocalTag()
        } extraActions: { EmptyView() }
    }

    private func subtitle(_ agent: AgentProfile, activity: AgentActivity) -> String {
        if activity != .idle { return String(localized: activity.label) }
        let summary = agent.roleSummary
        return summary.isEmpty ? agent.tone.displayNameText : summary
    }

    private func countBadge(_ count: Int) -> some View {
        Text("\(count)")
            .font(.system(size: ClaudeTheme.size(10), weight: .semibold).monospacedDigit())
            .foregroundStyle(ClaudeTheme.textOnAccent)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(ClaudeTheme.accent))
    }
}
