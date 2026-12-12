import AgentManagementUI
import RxAgentManagement
import Combine
import CryptoKit
import ImageIO
import UniformTypeIdentifiers
import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI

/// The Agents directory is the root for both paired and cloud conversations.
struct MobileAssistantView: View {
    static let selectionKey = "flowcy.assistant.selection"

    private struct SavedChat: Codable {
        enum Route: Codable {
            case cloud(String)
            case earlier(UUID)
        }

        let accountID: String
        let route: Route
    }

    @EnvironmentObject private var state: MobileAppState
    @Environment(FlowcyAgentState.self) private var cloud
    @State private var destination: FlowcyAgentView.Destination?
    @State private var didLoadCloudDirectory = false
    @AppStorage(Self.selectionKey) private var selection = ""
    var onPair: () -> Void
    var onOpenRemote: () -> Void
    @State private var editing: MobileAgentEditorDraft?
    @State private var deleting: AgentHubAgent?
    @State private var status: String?
    @State private var error: String?
    @State private var showingAgentActions = false
    @State private var showingPairedComputers = false
    /// Runs after the paired-computers sheet finishes dismissing, so the next
    /// presentation (paired workspace or pairing) isn't presented on top of it.
    @State private var afterComputerPickerDismiss: (() -> Void)?
    /// Picked in the actions sheet; delivered once the sheet finishes dismissing.
    @State private var pendingAgentAction: MobileAgentAction?
    /// Delivered to the conversation view, which performs it.
    @State private var agentAction: MobileAgentAction?

    private var selectedAgent: AgentHubAgent? {
        guard state.isPaired, let id = UUID(uuidString: selection) else { return nil }
        return state.agentHub.agent(id: id)
    }

    private var savedChat: SavedChat? {
        guard selection.hasPrefix("{") else { return nil }
        return try? JSONDecoder().decode(SavedChat.self, from: Data(selection.utf8))
    }

    private var restorableChat: FlowcyAgentView.Destination? {
        guard let savedChat, savedChat.accountID == cloud.activeAccountID else { return nil }
        switch savedChat.route {
        case .cloud(let id):
            guard didLoadCloudDirectory else { return nil }
            return (cloud.cloudGroups.first { $0.id == id } ?? cloud.cloudDirectConversations.first { $0.id == id })
                .map(FlowcyAgentView.Destination.conversation)
        case .earlier(let id):
            return cloud.earlierChat(id: id).map { _ in .earlier(id) }
        }
    }

    private var chatPresentation: Binding<FlowcyAgentView.Destination?> {
        Binding(get: { destination }, set: { chat in
            destination = chat
            if chat == nil, savedChat?.accountID == cloud.activeAccountID { selection = "" }
        })
    }

    private var directory: some View {
        FlowcyAgentView(
            macAgents: state.isPaired ? state.agentHub.agents.map { .init(agent: $0, state: state) } : [],
            desktopName: state.isPaired ? state.pairedDesktopName : nil,
            onSelectMac: { selection = $0.uuidString },
            onNewMac: newAgent,
            onOpen: { chat in
                remember(chat)
                destination = chat
            }
        )
    }

    var body: some View {
        let selectedAgent = selectedAgent
        Group {
            if let agent = selectedAgent {
                MobileAgentConversationView(
                    agent: agent,
                    action: $agentAction,
                    onEdit: { editing = MobileAgentEditorDraft(profile: agent.profile, isNew: false) },
                    onDelete: { deleting = agent }
                )
                .id(agent.id)
                .id(state.pairedDesktopPubkey)
            } else {
                directory
                    .toolbar { FlowcyRemoteToolbar() }
            }
        }
        .toolbar {
            if let selectedAgent {
                ToolbarItem(placement: .topBarLeading) {
                    MobileAgentBackButton { selection = "" }
                }
                ToolbarItem(placement: .topBarLeading) {
                    MobileAssistantPicker(item: .init(agent: selectedAgent, state: state)) {
                        showingAgentActions = true
                    }
                    .equatable()
                }
                .sharedBackgroundVisibility(.hidden)
            }
        }
        .navigationDestination(item: chatPresentation) { chat in
            switch chat {
            case .conversation(let conversation):
                FlowcyCloudChatView(conversation: conversation).id(conversation.id)
            case .earlier(let id):
                if let conversation = cloud.earlierChat(id: id) {
                    FlowcyEarlierChatView(conversation: conversation) { next in
                        guard destination == .earlier(id) else { return }
                        remember(next.map(FlowcyAgentView.Destination.conversation) ?? .earlier(id))
                    }
                    .id(id)
                }
            }
        }
        .onChange(of: restorableChat, initial: true) { _, chat in
            if destination == nil { destination = chat }
        }
        .task(id: cloud.activeAccountID) {
            await cloud.loadCloudDirectory()
            if !Task.isCancelled { didLoadCloudDirectory = true }
        }
        .onChange(of: selection) { previous, current in
            if UUID(uuidString: current) != nil { destination = nil }
            if UUID(uuidString: previous) != nil || UUID(uuidString: current) != nil {
                MobileHaptics.buttonTap()
            }
        }
        .task(id: state.pairedDesktopPubkey) {
            if state.isPaired { try? await state.sendAgentPayload(.agentRequest(.init(operation: .refresh))) }
        }
        // Presented from here, not from the conversation's toolbar: every
        // streamed message re-renders the conversation and its toolbar, which
        // kept rebuilding a toolbar menu so it couldn't be scrolled.
        .sheet(isPresented: $showingAgentActions, onDismiss: {
            if pendingAgentAction == .pairedComputers {
                showingPairedComputers = true
            } else {
                agentAction = pendingAgentAction
            }
            pendingAgentAction = nil
        }) {
            if let agent = selectedAgent {
                MobileAgentActionsSheet(
                    agent: agent,
                    allowsViewingScreen: state.agentHub.remoteAccess.allowsViewing,
                    hasEvents: state.agentHub.hooks != nil,
                    hasPhoneMessages: !agent.profile.phoneMessages.isEmpty,
                    onAction: { action in
                        pendingAgentAction = action
                        showingAgentActions = false
                    },
                    onClose: { showingAgentActions = false }
                )
                .equatable()
                .environmentObject(state)
            }
        }
        .sheet(isPresented: $showingPairedComputers, onDismiss: {
            let action = afterComputerPickerDismiss
            afterComputerPickerDismiss = nil
            action?()
        }) {
            MobilePairedComputersView(onSelect: { desktop in
                await state.switchPairedDesktop(desktop)
                afterComputerPickerDismiss = onOpenRemote
                showingPairedComputers = false
            }, onPair: {
                afterComputerPickerDismiss = onPair
                showingPairedComputers = false
            })
            .mobileSheetPresentation()
        }
        .sheet(item: $editing) { draft in
            MobileAgentEditorSheet(draft: draft) { saved in
                if draft.isNew { selection = saved.uuidString }
            }
            .environmentObject(state)
            .mobileSheetPresentation([.large])
        }
        .confirmationDialog(
            "Delete agent and its schedules, memory, and jobs?",
            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
            titleVisibility: .visible,
            presenting: deleting
        ) { agent in
            Button("Delete \(agent.profile.displayName)", role: .destructive) { delete(agent) }
        } message: { _ in
            Text("Its conversations stay in history and search on your Mac.")
        }
        .alert("Could Not Delete Agent", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) { error = nil }
        } message: { Text(error ?? "") }
        .overlay {
            if let status {
                ProgressView(status)
                    .padding()
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            }
        }
    }

    private func remember(_ chat: FlowcyAgentView.Destination) {
        guard let accountID = cloud.activeAccountID else { return }
        let route: SavedChat.Route
        switch chat {
        case .conversation(let conversation): route = .cloud(conversation.id)
        case .earlier(let id): route = .earlier(id)
        }
        if let data = try? JSONEncoder().encode(SavedChat(accountID: accountID, route: route)) {
            selection = String(decoding: data, as: UTF8.self)
        }
    }

    private func newAgent() {
        let count = state.agentHub.agents.count
        let pets = MobilePetPreset.allCases
        let profile = AgentProfile(name: "", colorHex: AgentProfile.palette[count % AgentProfile.palette.count],
                                   petLookId: pets[count % pets.count].rawValue)
        editing = MobileAgentEditorDraft(profile: profile, isNew: true)
    }

    private func delete(_ agent: AgentHubAgent) {
        deleting = nil
        status = String(localized: "Deleting \(agent.profile.displayName)…")
        Task {
            do {
                _ = try await state.performAgentRequest(.init(operation: .deleteAgent, agentID: agent.id))
                if selection == agent.id.uuidString { selection = "" }
                MobileHaptics.connected()
            } catch {
                self.error = error.localizedDescription
                MobileHaptics.connectionError()
            }
            status = nil
        }
    }
}

@MainActor
enum MobileAgentPictures {
    private static let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 100
        return cache
    }()

    static func image(_ agent: AgentHubAgent, host: String) -> UIImage? {
        image(agent.avatarPNG, agentID: agent.id, host: host)
    }

    static func image(_ png: Data?, agentID: UUID, host: String) -> UIImage? {
        guard let data = png, data.count <= AgentHubAgent.maximumAvatarBytes else { return nil }
        let digest = Data(SHA256.hash(data: data)).base64EncodedString()
        let key = "\(host)/\(agentID)/\(digest)" as NSString
        if let cached = cache.object(forKey: key) { return cached }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == UTType.png.identifier,
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int, (1...256).contains(width),
              let height = props[kCGImagePropertyPixelHeight] as? Int, (1...256).contains(height),
              let frame = CGImageSourceCreateImageAtIndex(source, 0, nil),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { return nil }
        let image = UIImage(cgImage: frame, scale: CGFloat(max(width, height)) / 28, orientation: .up)
        cache.setObject(image, forKey: key)
        return image
    }
}

// MARK: - Conversation

/// One agent's ongoing conversation. Like the Mac's Agents tab it never ends:
/// every message continues the same thread, which the Mac shares too.
private struct MobileAgentConversationView: View {
    @EnvironmentObject private var state: MobileAppState
    let agent: AgentHubAgent
    /// An action picked in the agent actions sheet, performed here.
    @Binding var action: MobileAgentAction?
    let onEdit: () -> Void
    let onDelete: () -> Void
    /// The thread the first message started, until the Mac's hub update links it.
    @State private var startedSessionID: String?
    @State private var confirmsClear = false

    private var sessionID: String? { agent.primarySessionId ?? startedSessionID }

    var body: some View {
        Group {
            if let sessionID {
                MobileChatView(sessionID: sessionID, showsThreadToolbar: false, attachmentAgent: agent)
                    .agentMessageDeletion(conversationID: sessionID, enabled: state.isPaired) { [peer = state.pairedDesktopPubkey] deletion in
                        guard state.pairedDesktopPubkey == peer else { throw CancellationError() }
                        let result = try await state.performAgentRequest(.init(
                            operation: .deleteMessage, messageDeletion: deletion,
                            messageSessionID: state.resolveSessionID(sessionID)
                        ))
                        if state.pairedDesktopPubkey == peer {
                            state.applyAgentMessageDeletion(deletion, session: result.sessionID ?? sessionID)
                        }
                    }
                    .id(sessionID)
            } else {
                MobileAgentFirstMessageView(agent: agent) { startedSessionID = $0 }
            }
        }
        .toolbar {
            if agent.capacities?.contains("voiceChat") != false,
               let desktop = state.activePairedDesktop, desktop.voiceCalls?.supports(.phone) == true,
               let sessionID, let session = state.sessionSummary(sessionID: sessionID),
               !session.isArchived, let provider = session.voiceProvider {
                ToolbarItem(placement: .topBarTrailing) {
                    MobileVoiceCallButton(target: .init(
                        conversation: .thread(projectID: session.projectId, sessionID: session.id,
                                              provider: provider, workspaceID: session.voiceWorkspaceID),
                        title: session.title, agentProfileID: agent.id
                    ), name: agent.profile.displayName, desktop: desktop, agent: agent)
                }
            }
        }
        .onChange(of: action) { _, picked in
            guard let picked else { return }
            action = nil
            perform(picked)
        }
        .confirmClearingAgentMessages(isPresented: $confirmsClear, agentName: agent.profile.displayName) {
            var request = AgentRequestPayload(operation: .clearMessages, agentID: agent.id)
            request.previousMessageClearID = agent.profile.lastMessageClearID
            _ = try await state.performAgentRequest(request)
            state.agentOutbox.removeAll(for: agent.id)
            startedSessionID = nil
        }
        .onChange(of: agent.profile.lastMessageClearID) { startedSessionID = nil }
        .onChange(of: state.agentOutbox.conversations[agent.id]) { _, session in
            if let session { startedSessionID = session }
        }
        .onChange(of: agent.primarySessionId) { _, id in
            if id != nil { startedSessionID = nil }
        }
    }

    private func perform(_ action: MobileAgentAction) {
        switch action {
        case .edit: onEdit()
        case .viewScreen:
            if agent.capacities?.contains("remoteDesktop") != false && state.agentHub.remoteAccess.allowsViewing {
                state.showingAgentScreen = true
            }
        case .clearMessages: confirmsClear = true
        case .delete: onDelete()
        case .pairedComputers: break // Presented by the Agent tab after the actions sheet closes.
        }
    }
}

/// Actions from the agent actions sheet that leave it; pages push inside it.
private enum MobileAgentAction: Equatable {
    case edit, viewScreen, pairedComputers, clearMessages, delete
}

/// The agent's actions, presented as a sheet. Pages (Subagents, Memory, …)
/// push inside the sheet; actions that open something else close it first.
/// `Equatable` over its display fields so chat stream updates don't re-render
/// the list while it's open; pushed pages observe app state themselves.
private struct MobileAgentActionsSheet: View, Equatable {
    @Environment(FlowcyAgentState.self) private var cloud
    @EnvironmentObject private var state: MobileAppState
    let agent: AgentHubAgent
    private var agentID: UUID { agent.id }
    private var agentName: String { agent.profile.displayName }
    let allowsViewingScreen: Bool
    let hasEvents: Bool
    let hasPhoneMessages: Bool
    let onAction: (MobileAgentAction) -> Void
    let onClose: () -> Void
    @State private var path: [AgentCapacity] = []

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.agentID == rhs.agentID
            && lhs.agentName == rhs.agentName
            && lhs.agent.capacities == rhs.agent.capacities
            && lhs.allowsViewingScreen == rhs.allowsViewingScreen
            && lhs.hasEvents == rhs.hasEvents
            && lhs.hasPhoneMessages == rhs.hasPhoneMessages
    }

    private var managed: LocalAgent {
        var ops = AgentOperations()
        ops.register(.editAgent) { onAction(.edit) }
        ops.register(.remoteDesktop, enabled: allowsViewingScreen) { onAction(.viewScreen) }
        ops.register(.subagents) { path.append(.subagents) }
        ops.register(.activity) { path.append(.activity) }
        ops.register(.memory) { path.append(.memory) }
        ops.register(.email) { path.append(.email) }
        ops.register(.schedules) { path.append(.schedules) }
        if hasEvents { ops.register(.events) { path.append(.events) } }
        if hasPhoneMessages { ops.register(.messages) { path.append(.messages) } }
        ops.register(.clearMessages) { onAction(.clearMessages) }
        ops.register(.deleteAgent) { onAction(.delete) }
        return agent.managedAgent(state: state, operations: ops)
    }

    var body: some View {
        AgentActionsSheet(agent: managed, path: $path, close: onClose) {
            Section("Devices") {
                Button("Paired Macs", systemImage: "desktopcomputer") {
                    MobileHaptics.buttonTap()
                    onAction(.pairedComputers)
                }
                .accessibilityIdentifier("agent-paired-macs")
            }
        } destination: { feature in
            destination(feature)
        }
    }

    @ViewBuilder
    private func destination(_ page: AgentCapacity) -> some View {
        switch page {
        case .subagents: MobileAgentJobsView(agentID: agentID, assignments: true)
        case .activity: MobileAgentJobsView(agentID: agentID)
        case .memory: MobileAgentMemoryView(agentID: agentID)
        case .schedules: MobileAgentSchedulesView(agentID: agentID)
        case .events: MobileAgentEventsView(agentID: agentID).navigationTitle("Events")
        case .email:
            LocalAgentMailboxView(id: agentID, name: agentName, api: cloud.cloudTransport as? CloudAgentClient)
                .id(cloud.activeAccountID)
        case .messages: MobileAgentMessagesView(agentID: agentID)
        default: EmptyView()
        }
    }
}

struct AgentActionsSheet<Extra: View, Destination: View>: View {
    let agent: any AgentInterface
    @Binding var path: [AgentCapacity]
    let close: () -> Void
    @ViewBuilder let extra: () -> Extra
    @ViewBuilder let destination: (AgentCapacity) -> Destination
    @State private var detent: PresentationDetent = .large

    var body: some View {
        NavigationStack(path: $path) {
            List {
                AgentActionList(agent, sections: [.agent, .workspace, .resources, .conversation]) {
                    MobileHaptics.buttonTap()
                }
                extra()
                AgentActionList(agent, sections: [.management]) { MobileHaptics.buttonTap() }
            }
            .accessibilityIdentifier("agent-actions-list")
            .navigationTitle(agent.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { doneButton }
            .navigationDestination(for: AgentCapacity.self) { feature in
                if agent.supports(feature) {
                    destination(feature).toolbar { doneButton }
                }
            }
        }
        .onChange(of: path) { if !path.isEmpty { detent = .large } }
        .presentationDetents([.medium, .large], selection: $detent)
        .presentationDragIndicator(.hidden)
        .interactiveDismissDisabled(true)
    }

    private var doneButton: some ToolbarContent {
        ToolbarItem(placement: .confirmationAction) {
            Button("Done") { MobileHaptics.buttonTap(); close() }
        }
    }
}

// MARK: - Agent pages

private struct MobileAgentJobsView: View {
    @EnvironmentObject private var state: MobileAppState
    let agentID: UUID
    var assignments = false
    @State private var retrying: AgentJob?
    @State private var cancelling: AgentJob?
    @State private var working = false
    @State private var actionError: String?

    var body: some View {
        let jobs = state.agentHub.jobs(for: agentID).filter { $0.isAssignment == assignments }
        List(jobs) { job in
            NavigationLink {
                if let key = job.sessionKey {
                    MobileChatView(sessionID: key)
                } else {
                    ScrollView {
                        MarkdownContentView(text: job.errorMessage ?? job.resultSummary ?? job.prompt).padding()
                    }
                    .navigationTitle(job.title)
                }
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Label(job.title, systemImage: job.kind.systemImage)
                    if let presentation = job.presentation {
                        Text([presentation.ownerName, presentation.projectName].compactMap { $0 }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary)
                        Text(job.status.isActive ? presentation.phase.displayName : job.status.displayName)
                            .font(.caption)
                        if let detail = presentation.statusLine(title: job.title) {
                            Text(detail).font(.caption).foregroundStyle(.secondary)
                        }
                    } else {
                        Text(job.status.displayName).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .contextMenu {
                if assignments && job.status.isActive {
                    if job.presentation?.phase == .deliveryUnconfirmed {
                        Button("Send Again…") { retrying = job }
                    }
                    Button("Cancel Assignment…", role: .destructive) { cancelling = job }
                }
            }
        }
        .overlay {
            if jobs.isEmpty {
                ContentUnavailableView(assignments ? "No Subagents Yet" : "No Activity Yet", systemImage: assignments ? "person.2" : "tray")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle(assignments ? "Subagents" : "Activity")
        .overlay { if working { ProgressView().padding().background(.regularMaterial, in: Capsule()) } }
        .confirmationDialog("Send this assignment again?", isPresented: presented($retrying), presenting: retrying) { job in
            Button("Send Again") { perform(.retryJobDelivery, job: job) }
        } message: { _ in Text("The helper may already have acted. Check its thread before retrying.") }
        .confirmationDialog("Cancel this assignment?", isPresented: presented($cancelling), presenting: cancelling) { job in
            Button("Cancel Assignment", role: .destructive) { perform(.cancelJob, job: job) }
        }
        .alert("Could Not Update Assignment", isPresented: presented($actionError)) {
            Button("OK", role: .cancel) {}
        } message: { Text(actionError ?? "") }
    }

    private func presented<T>(_ item: Binding<T?>) -> Binding<Bool> {
        Binding(get: { item.wrappedValue != nil }, set: { if !$0 { item.wrappedValue = nil } })
    }

    private func perform(_ operation: AgentRequestPayload.Operation, job: AgentJob) {
        guard !working else { return }
        working = true
        MobileHaptics.buttonTap()
        Task {
            defer { working = false }
            do {
                _ = try await state.performAgentRequest(.init(operation: operation, agentID: agentID, jobID: job.id))
                MobileHaptics.connected()
            } catch {
                actionError = error.localizedDescription
                MobileHaptics.connectionError()
            }
        }
    }
}

private struct MobileAgentSchedulesView: View {
    @EnvironmentObject private var state: MobileAppState
    let agentID: UUID

    var body: some View {
        let tasks = state.agentHub.schedules(for: agentID)
        List(tasks) { task in
            LabeledContent(task.name, value: task.dueAt?.formatted() ?? task.cronExpression)
        }
        .overlay {
            if tasks.isEmpty {
                ContentUnavailableView("No Schedules", systemImage: "calendar")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle("Schedules")
    }
}

private struct MobileAgentMessagesView: View {
    @EnvironmentObject private var state: MobileAppState
    let agentID: UUID

    var body: some View {
        let notices = state.agentHub.agent(id: agentID)?.profile.phoneMessages ?? []
        List(notices) { notice in
            VStack(alignment: .leading, spacing: 4) {
                MarkdownContentView(text: notice.body, style: .rxCodeCompact)
                Text(notice.sentAt, format: .dateTime).font(.caption).foregroundStyle(.secondary)
                if let session = notice.sessionID {
                    NavigationLink("Open Conversation") { MobileChatView(sessionID: session) }
                }
            }
        }
        .overlay {
            if notices.isEmpty {
                ContentUnavailableView("No Messages", systemImage: "bell")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle("Messages from Agent")
    }
}

// MARK: - Requests

enum MobileAgentRequestError: LocalizedError {
    case timedOut
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .timedOut: String(localized: "The Mac has not confirmed the change. Check RxCode on your Mac before retrying.")
        case .failed(let message): message.isEmpty ? String(localized: "The Mac could not complete the request.") : message
        }
    }
}

extension MobileAppState {
    func sendAgentPayload(_ payload: RxCodeSync.Payload) async throws {
        guard isPaired else { throw URLError(.notConnectedToInternet) }
        try await client.send(payload, toHex: pairedDesktopPubkey)
    }

    /// Sends `request` and waits for the Mac's matching result.
    func performAgentRequest(_ request: AgentRequestPayload, timeout: Duration = .seconds(30)) async throws -> AgentResultPayload {
        let id = request.clientRequestID
        let result = try await withThrowingTaskGroup(of: AgentResultPayload?.self) { group in
            group.addTask { @MainActor in
                // `@Published` replays its current value, so a result that lands
                // before this loop subscribes is still seen.
                for await result in self.$latestAgentResult.values where result?.clientRequestID == id {
                    return result
                }
                return nil
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw MobileAgentRequestError.timedOut
            }
            defer { group.cancelAll() }
            try await sendAgentPayload(.agentRequest(request))
            guard let first = try await group.next(), let result = first else { throw MobileAgentRequestError.timedOut }
            return result
        }
        guard result.ok else { throw MobileAgentRequestError.failed(result.error ?? "") }
        return result
    }
}
