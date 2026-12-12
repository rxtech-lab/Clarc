import AgentManagementUI
import RxAgentManagement
import RxAuthSwift
import RxCodeChatKit
import RxCodeCore
import SwiftUI

/// The Agents tab: a sidebar to pick an agent (or the team overview and
/// workspace schedules) beside the selected page.
struct AgentHubView: View {
    private static let lastOpenedAgentKey = "lastOpenedAgentID"

    @Environment(AppState.self) private var state
    @Environment(WindowState.self) private var window
    @SceneStorage("agentHubSidebarVisible") private var showsSidebar = true
    @State private var page: AgentHubPage = .team
    @State private var draft: AgentProfile?
    @State private var deleting: AgentProfile?
    @State private var showsRemoteAccess = false
    @State private var status: String?
    @State private var cloud = DesktopCloudAgentDirectory()
    @State private var cloudSheet: CloudSheet?
    @State private var cloudError: String?
    @State private var projectGroupSheet: GroupDestination?
    @State private var needsProject = false

    private struct GroupDestination: Identifiable {
        let projectID: UUID
        let groupID: UUID?
        var id: UUID { groupID ?? projectID }
    }

    private enum CloudSheet: Identifiable {
        case newAgent, newGroup, signIn
        case edit(CloudAgentContact)
        case setup(CloudAgentContact)

        var id: String {
            switch self {
            case .newAgent: "new-agent"
            case .newGroup: "new-group"
            case .signIn: "sign-in"
            case .setup(let contact): "setup-\(contact.id)"
            case .edit(let contact): "edit-\(contact.id)"
            }
        }
    }

    private var cloudAccountID: String? { state.isSignedIn ? state.rxUser?.id : nil }
    private var cloudAPI: CloudAgentClient? { cloud.accountID == cloudAccountID ? cloud.api : nil }

    private var selection: Binding<AgentHubPage> {
        Binding(
            get: { window.showsWorkspaceConversation ? .conversations : page },
            set: selectPage
        )
    }

    var body: some View {
        HStack(spacing: 0) {
            if showsSidebar {
                AgentHubSidebar(
                    page: selection,
                    onNew: newAgent,
                    onNewCloud: { cloudSheet = .newAgent },
                    onGroup: openProjectGroup,
                    onEdit: { draft = $0 },
                    onDelete: { deleting = $0 },
                    onRemoteAccess: { showsRemoteAccess = true },
                    cloud: cloudAPI == nil ? nil : cloud,
                    onSelectCloud: openCloudConversation,
                    onEditCloud: { cloudSheet = .edit($0) },
                    onRetryAvatar: retryAvatar
                )
                .frame(width: 272)
                .transition(.move(edge: .leading))
                Rectangle().fill(ClaudeTheme.divider).frame(width: 1)
            }
            pageContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(ClaudeTheme.background)
        }
        .clipped()
        .onAppear {
            if window.agentHubEntryRequested {
                restoreEntryPage()
            } else {
                syncPageWithWindow()
            }
        }
        .onChange(of: window.agentHubEntryRequested) { _, _ in restoreEntryPage() }
        .onChange(of: state.agentHubLoaded) { _, _ in restoreEntryPage() }
        .onChange(of: window.selectedProject?.id) { _, _ in syncPageWithWindow() }
        .onChange(of: window.currentSessionId) { _, _ in syncPageWithWindow() }
        .onChange(of: state.agentProfiles.map(\.id)) { _, ids in
            if case .agent(let id) = page, !ids.contains(id) { page = .team }
        }
        .onChange(of: selection.wrappedValue) { _, destination in
            if destination == .team, cloudAPI != nil {
                Task { await cloud.refresh() }
            }
        }
        .task(id: cloudAccountID) {
            if cloud.accountID != cloudAccountID {
                if case .cloudConversation = page { page = .team }
                if cloudSheet?.id != "sign-in" { cloudSheet = nil }
                cloudError = nil
                let account = cloudAccountID
                cloud.setAccount(account, api: account.map(state.makeCloudAPI(accountID:)))
            }
            await cloud.refresh()
        }
        .task(id: pendingPortraits) {
            guard !pendingPortraits.isEmpty else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(4)) } catch { return }
                await cloud.refresh()
            }
        }
        .sheet(item: $draft) { profile in AgentProfileEditor(profile: profile) }
        .sheet(isPresented: $showsRemoteAccess) { AgentRemoteAccessView() }
        .sheet(item: $projectGroupSheet) { target in
            ProjectGroupView(projectID: target.projectID, projects: state.projects,
                             members: state.localGroupMembers + state.groupContacts,
                             groups: state.localGroups + state.cloudGroups,
                             creating: target.groupID == nil, opening: target.groupID, submit: state.performGroupCommand)
        }
        .alert("Open a project first", isPresented: $needsProject) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Open a project to create a group for its agents.")
        }
        .sheet(item: $cloudSheet) { sheet in cloudSheetContent(sheet) }
        .confirmationDialog(
            "Delete agent and its schedules, memory, and jobs?",
            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
            presenting: deleting
        ) { agent in
            Button("Delete \(agent.displayName)", role: .destructive) { delete(agent) }
        } message: { _ in
            Text("Its conversations stay in history and search.")
        }
        .alert("Cloud Agents", isPresented: Binding(
            get: { cloudError != nil }, set: { if !$0 { cloudError = nil } }
        )) {
            Button("OK", role: .cancel) { cloudError = nil }
        } message: {
            Text(cloudError ?? "")
        }
        .overlay { if let message = status ?? cloud.status { PetActionStatusOverlay(message: message) } }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("agent-hub-view")
    }

    @ViewBuilder
    private var pageContent: some View {
        if window.conversationOpening != nil {
            ConversationOpeningView()
        } else if window.agentHubEntryRequested {
            ProgressView()
        } else {
            selectedPage
        }
    }

    @ViewBuilder
    private var selectedPage: some View {
        switch selection.wrappedValue {
        case .conversations:
            AgentWorkspaceConversationView(sidebarVisible: $showsSidebar)
        case .team:
            AgentTeamOverview(
                sidebarVisible: $showsSidebar,
                onSelect: { selectPage(.agent($0)) },
                onNew: newAgent,
                cloud: cloudAPI == nil ? nil : cloud,
                onNewCloud: { cloudSheet = .newAgent },
                onNewGroup: { cloudSheet = .newGroup },
                onSignIn: { cloudSheet = .signIn },
                onSelectCloud: openCloudConversation,
                onEditCloud: { cloudSheet = .edit($0) },
                onRetryAvatar: retryAvatar,
                onSelectGroup: { selectPage(.cloudConversation($0.id)) },
                onEditLocal: { draft = $0 }
            )
        case .cloudConversation(let id):
            if let api = cloudAPI, let conversation = cloud.conversation(id) {
                AgentWorkspaceConversationView(
                    sidebarVisible: $showsSidebar,
                    cloud: DesktopCloudConversationContext(
                        conversation: conversation,
                        contacts: cloud.contacts,
                        directory: cloud,
                        api: api,
                        onUpdate: { [account = cloudAccountID] conversation in
                            if cloudAccountID == account { cloud.replace(conversation) }
                        },
                        onRefreshDirectory: { [account = cloudAccountID] in
                            if cloudAccountID == account { await cloud.refresh() }
                        },
                        onRevoke: { [account = cloudAccountID] in
                            if cloudAccountID == account { cloud.removeConversation(id) }
                        },
                        onBack: { selectPage(.team) }
                    )
                )
                .id("\(cloudAccountID ?? "")-\(id)")
            } else {
                ContentUnavailableView {
                    Label("Conversation Unavailable", systemImage: "bubble.left.and.exclamationmark.bubble.right")
                } actions: {
                    Button("Back to Team") { selectPage(.team) }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        case .agent(let id):
            if let agent = state.agentProfile(id: id) {
                AgentDetailView(
                    agent: agent, cloudAPI: cloudAPI, accountID: cloudAccountID,
                    sidebarVisible: $showsSidebar,
                    onEdit: { draft = agent },
                    onDelete: { deleting = agent },
                    onSelectAgent: { selectPage(.agent($0)) }
                )
                .id(id)
            } else {
                ContentUnavailableView("Agent Not Found", systemImage: "person.crop.circle.badge.questionmark")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        case .schedules:
            VStack(spacing: 0) {
                AgentPageHeader(sidebarVisible: $showsSidebar) {
                    Label("Workspace Schedules", systemImage: "calendar.badge.clock")
                        .font(.system(size: ClaudeTheme.size(14), weight: .semibold))
                        .foregroundStyle(ClaudeTheme.textPrimary)
                }
                ClaudeThemeDivider()
                ScheduledTasksView()
            }
        }
    }

    private var pendingPortraits: [String] {
        guard cloudAPI != nil else { return [] }
        return cloud.contacts.filter { ["queued", "generating"].contains($0.avatarStatus) }.map(\.id).sorted()
    }

    @ViewBuilder
    private func cloudSheetContent(_ sheet: CloudSheet) -> some View {
        if case .signIn = sheet {
            RxAuthSignInView(subtitle: "Sign in with rxlab to use Cloud Agents.")
        } else if let api = cloudAPI {
            switch sheet {
            case .newAgent:
                CloudAgentProfileEditor(agent: nil, api: api, onSaved: { await cloud.refresh() },
                                        onCreated: { [account = cloudAccountID] agent in
                    if account == cloudAccountID { cloudSheet = .setup(agent) }
                })
            case .setup(let agent):
                CloudAgentSetupView(agent: agent, api: api, onUpdated: { await cloud.refresh() })
            case .edit(let contact):
                CloudAgentProfileEditor(agent: contact, api: api, onSaved: { await cloud.refresh() })
            case .newGroup:
                DesktopCloudGroupEditor(contacts: cloud.contacts, api: api) { [account = cloudAccountID] group in
                    guard cloudAccountID == account else { return }
                    cloud.replace(group)
                    selectPage(.cloudConversation(group.id))
                }
            case .signIn:
                EmptyView()
            }
        }
    }

    private func openProjectGroup(_ group: ProjectGroup?) {
        let current = state.projects.first { $0.id == window.selectedProject?.id }
        guard let projectID = group?.projectID ?? current?.id ?? state.projects.first?.id else {
            if cloudAPI != nil { cloudSheet = .newGroup } else { needsProject = true }
            return
        }
        projectGroupSheet = GroupDestination(projectID: projectID, groupID: group?.id)
    }

    private func openCloudConversation(_ contact: CloudAgentContact) {
        if let existing = cloud.existingDirectConversation(for: contact) {
            selectPage(.cloudConversation(existing.id))
            return
        }
        let account = cloudAccountID
        Task {
            do {
                guard let conversation = try await cloud.directConversation(for: contact),
                      cloudAccountID == account else { return }
                selectPage(.cloudConversation(conversation.id))
            } catch {
                if cloudAccountID == account { cloudError = error.localizedDescription }
            }
        }
    }

    private func retryAvatar(_ contact: CloudAgentContact) {
        let account = cloudAccountID
        Task {
            do { try await cloud.retryAvatar(for: contact) }
            catch { if cloudAccountID == account { cloudError = error.localizedDescription } }
        }
    }

    private func restoreEntryPage() {
        guard window.agentHubEntryRequested, state.agentHubLoaded || AppSupport.isUnitTesting else { return }
        if state.agentProfiles.isEmpty && !state.isSignedIn {
            selectPage(.conversations)
        } else if let saved = state.workspaceDefaults.string(for: Self.lastOpenedAgentKey),
                  let id = UUID(uuidString: saved), state.agentProfile(id: id) != nil {
            selectPage(.agent(id))
        } else {
            selectPage(.team)
        }
    }

    private func selectPage(_ destination: AgentHubPage) {
        window.agentHubEntryRequested = false
        if destination == .conversations {
            state.openWorkspaceConversations(in: window)
        } else {
            window.cancelSessionSwitchTask()
            window.showsWorkspaceConversation = false
            showPage(destination)
        }
    }

    private func showPage(_ destination: AgentHubPage) {
        page = destination
        if case .agent(let id) = destination {
            state.workspaceDefaults.set(id.uuidString, for: Self.lastOpenedAgentKey)
        }
    }

    /// Follows the window when a notification, search or the phone opens an agent's thread.
    private func syncPageWithWindow() {
        guard !window.agentHubEntryRequested, !window.showsWorkspaceConversation,
              let projectId = window.selectedProject?.id,
              let owner = state.agentOwning(projectId: projectId) else { return }
        showPage(.agent(owner.agent.id))
    }

    private func newAgent() {
        let count = state.agentProfiles.count
        draft = AgentProfile(
            name: "",
            colorHex: AgentProfile.palette[count % AgentProfile.palette.count],
            petLookId: PetLook.builtins[count % PetLook.builtins.count].id
        )
    }

    private func delete(_ agent: AgentProfile) {
        deleting = nil
        status = String(localized: "Deleting \(agent.displayName)…")
        Task {
            await state.deleteAgent(id: agent.id)
            status = String(localized: "Agent deleted")
            try? await Task.sleep(for: .seconds(1.2))
            status = nil
        }
    }
}

enum AgentHubPage: Hashable {
    case team
    case conversations
    case agent(UUID)
    case cloudConversation(String)
    case schedules
}

enum AgentHubLayout {
    /// Shared by the sidebar and page headers so their dividers line up.
    static let headerHeight: CGFloat = 52
}

/// The top bar of an Agents page, with the sidebar toggle.
struct AgentPageHeader<Content: View, Trailing: View>: View {
    @Binding var sidebarVisible: Bool
    @ViewBuilder var content: Content
    @ViewBuilder var trailing: Trailing

    init(
        sidebarVisible: Binding<Bool>,
        @ViewBuilder content: () -> Content,
        @ViewBuilder trailing: () -> Trailing = { EmptyView() }
    ) {
        _sidebarVisible = sidebarVisible
        self.content = content()
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: 12) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { sidebarVisible.toggle() }
            } label: {
                Image(systemName: "sidebar.left")
                    .font(.system(size: ClaudeTheme.size(14)))
                    .foregroundStyle(ClaudeTheme.textSecondary)
            }
            .buttonStyle(.borderless)
            .help(sidebarVisible ? "Hide agents sidebar" : "Show agents sidebar")
            .accessibilityIdentifier("agent-hub-sidebar-toggle")
            content
            Spacer(minLength: 8)
            trailing
        }
        .padding(.horizontal, 14)
        .frame(height: AgentHubLayout.headerHeight)
    }
}

// MARK: - Sidebar

struct AgentHubSidebar: View {
    @Environment(AppState.self) private var state
    @Binding var page: AgentHubPage
    let onNew: () -> Void
    let onNewCloud: () -> Void
    let onGroup: (ProjectGroup?) -> Void
    let onEdit: (AgentProfile) -> Void
    let onDelete: (AgentProfile) -> Void
    let onRemoteAccess: () -> Void
    let cloud: DesktopCloudAgentDirectory?
    let onSelectCloud: (CloudAgentContact) -> Void
    let onEditCloud: (CloudAgentContact) -> Void
    let onRetryAvatar: (CloudAgentContact) -> Void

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
                    Button("New Group", systemImage: "person.2.badge.plus") { onGroup(nil) }
                        .accessibilityIdentifier("agents-new-group")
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
        var operations = AgentOperations()
        operations.register(.editAgent) { onEditCloud(contact) }
        return profileRow(contact.managedAgent(api: api, operations: operations),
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
        HStack(spacing: 10) {
            AgentEditAvatar(agent, size: 34, pose: activity.avatarPose, tint: tint ?? ClaudeTheme.accent,
                            status: activity.avatarStatus, animated: selected || activity != .idle)
            Button(action: select) {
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
                .contentShape(Rectangle())
            }
            .accessibilityIdentifier(identifier)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusSmall).fill(selected ? ClaudeTheme.sidebarItemSelected : .clear))
        .buttonStyle(.plain)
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
        var operations = AgentOperations()
        operations.register(.editAgent) { onEdit(agent) }
        operations.register(.deleteAgent) { onDelete(agent) }
        return profileRow(agent.managedAgent(operations: operations), subtitle: subtitle(agent, activity: activity),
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

extension AppState {
    func makeCloudAPI(accountID: String) -> CloudAgentClient {
        let auth = rxAuth
        return CloudAgentClient(accountID: accountID) { forceRefresh in
            guard await MainActor.run(body: { auth.isAuthenticated && auth.user?.id == accountID }) else { return nil }
            let token = await auth.accessToken(forceRefresh: forceRefresh)
            guard await MainActor.run(body: { auth.isAuthenticated && auth.user?.id == accountID }) else { return nil }
            return token
        }
    }
}
