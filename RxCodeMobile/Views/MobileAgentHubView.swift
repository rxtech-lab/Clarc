import Combine
import CryptoKit
import ImageIO
import UniformTypeIdentifiers
import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI

/// The Agent tab: Flowcy's cloud assistant or one of the paired Mac's agents,
/// picked from the dropdown in the navigation bar.
struct MobileAssistantView: View {
    static let selectionKey = "flowcy.assistant.selection"

    @EnvironmentObject private var state: MobileAppState
    /// The selected agent's id, or empty for Flowcy.
    @AppStorage(Self.selectionKey) private var selection = ""
    var onPair: () -> Void
    var onOpenRemote: () -> Void
    @State private var editing: MobileAgentEditorDraft?
    @State private var deleting: AgentHubAgent?
    @State private var status: String?
    @State private var error: String?
    @State private var showingAssistantPicker = false
    /// Runs after the picker sheet finishes dismissing, so the next sheet
    /// (agent editor or pairing) isn't presented on top of it.
    @State private var afterPickerDismiss: (() -> Void)?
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

    private var pickerItems: [MobileAssistantPicker.Item] {
        guard state.isPaired else { return [] }
        return state.agentHub.agents.map { agent in
            MobileAssistantPicker.Item(
                id: agent.id,
                name: agent.profile.displayName,
                symbol: agent.profile.symbol,
                colorHex: agent.profile.colorHex,
                lookID: agent.profile.petLookId,
                activity: agent.profile.petLookId == nil ? .init() : state.petActivity(for: agent),
                spritePNG: agent.petSpritePNG,
                avatarPNG: agent.avatarPNG
            )
        }
    }

    var body: some View {
        let selectedAgent = selectedAgent
        Group {
            if let agent = selectedAgent {
                MobileAgentConversationView(
                    agent: agent,
                    action: $agentAction,
                    onShowActions: { showingAgentActions = true },
                    onEdit: { editing = MobileAgentEditorDraft(profile: agent.profile, isNew: false) },
                    onDelete: { deleting = agent }
                )
                .id(agent.id)
                .id(state.pairedDesktopPubkey)
            } else {
                FlowcyAgentView()
                    .toolbar { FlowcyRemoteToolbar() }
            }
        }
        .toolbar {
            ToolbarItem(placement: selectedAgent == nil ? .principal : .topBarLeading) {
                MobileAssistantPicker(
                    selectedID: selectedAgent?.id,
                    items: pickerItems,
                    desktopKey: state.pairedDesktopPubkey,
                    onOpen: { showingAssistantPicker = true }
                )
                .equatable()
            }
            .sharedBackgroundVisibility(selectedAgent == nil ? .automatic : .hidden)
        }
        .onChange(of: selection) { _, _ in MobileHaptics.buttonTap() }
        .task(id: state.pairedDesktopPubkey) {
            if state.isPaired { try? await state.sendAgentPayload(.agentRequest(.init(operation: .refresh))) }
        }
        .sheet(isPresented: $showingAssistantPicker, onDismiss: {
            let action = afterPickerDismiss
            afterPickerDismiss = nil
            action?()
        }) {
            MobileAssistantPickerSheet(
                selectedID: selectedAgent?.id,
                items: pickerItems,
                isPaired: state.isPaired,
                desktopName: state.pairedDesktopName,
                desktopKey: state.pairedDesktopPubkey,
                onSelect: { id in
                    selection = id
                    showingAssistantPicker = false
                },
                onAction: {
                    afterPickerDismiss = state.isPaired ? newAgent : onPair
                    showingAssistantPicker = false
                },
                onClose: { showingAssistantPicker = false }
            )
            .equatable()
            .mobileSheetPresentation([.medium, .large])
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
                    agentID: agent.id,
                    agentName: agent.profile.displayName,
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

/// The navigation-bar button that opens the assistant picker sheet.
/// Conforms to `Equatable` over only display fields so unrelated chat stream
/// updates don't re-render it.
private struct MobileAssistantPicker: View, Equatable {
    struct Item: Identifiable, Equatable {
        let id: UUID
        let name: String
        let symbol: String
        let colorHex: String
        let lookID: String?
        let activity: AgentActivitySnapshot
        let spritePNG: Data?
        let avatarPNG: Data?
    }

    let selectedID: UUID?
    let items: [Item]
    let desktopKey: String
    let onOpen: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.selectedID == rhs.selectedID
            && lhs.items == rhs.items
            && lhs.desktopKey == rhs.desktopKey
    }

    var body: some View {
        let selectedItem = items.first { $0.id == selectedID }
        let name = selectedItem?.name ?? String(localized: "Flowcy")
        Button {
            MobileHaptics.buttonTap()
            onOpen()
        } label: {
            HStack(spacing: 6) {
                if let item = selectedItem {
                    MobileAgentAvatar(
                        symbol: item.symbol,
                        colorHex: item.colorHex,
                        picture: MobileAgentPictures.image(item.avatarPNG, agentID: item.id, host: desktopKey),
                        lookID: item.lookID,
                        sprite: MobileAgentPictures.image(item.spritePNG, agentID: item.id, host: desktopKey),
                        activity: item.activity,
                        size: 40
                    )
                    .clipShape(Circle())
                } else {
                    Image(systemName: "sparkles").foregroundStyle(.tint)
                }
                Text(name)
                    .font(.headline)
                    .foregroundStyle(.primary)
                Image(systemName: "chevron.down")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("Choose assistant")
        .accessibilityValue(name)
        .accessibilityIdentifier("assistant-picker")
    }
}

/// Switches between Flowcy and the Mac's agents. It's a sheet presented from
/// `MobileAssistantView` rather than a popover anchored in the toolbar:
/// new messages rebuild the navigation bar items, which tore down the
/// popover's anchor and re-presented it scrolled back to the top.
private struct MobileAssistantPickerSheet: View, Equatable {
    let selectedID: UUID?
    let items: [MobileAssistantPicker.Item]
    let isPaired: Bool
    let desktopName: String
    let desktopKey: String
    let onSelect: (String) -> Void
    let onAction: () -> Void
    let onClose: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.selectedID == rhs.selectedID
            && lhs.items == rhs.items
            && lhs.isPaired == rhs.isPaired
            && lhs.desktopName == rhs.desktopName
            && lhs.desktopKey == rhs.desktopKey
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    assistantRow(id: nil, name: String(localized: "Flowcy")) {
                        Image(systemName: "sparkles").foregroundStyle(.tint)
                    }
                }
                if !items.isEmpty {
                    Section {
                        ForEach(items) { item in
                            assistantRow(id: item.id, name: item.name) {
                                MobileAgentAvatar(
                                    symbol: item.symbol,
                                    colorHex: item.colorHex,
                                    picture: MobileAgentPictures.image(item.avatarPNG, agentID: item.id, host: desktopKey),
                                    lookID: item.lookID,
                                    sprite: MobileAgentPictures.image(item.spritePNG, agentID: item.id, host: desktopKey),
                                    activity: item.activity,
                                    size: 28
                                )
                            }
                        }
                    } header: {
                        Text(desktopName.isEmpty ? String(localized: "Agents") : desktopName)
                    }
                }
                Section {
                    Button {
                        MobileHaptics.buttonTap()
                        onAction()
                    } label: {
                        Label(isPaired ? "New Agent…" : "Connect a Mac to Use Agents",
                              systemImage: isPaired ? "plus" : "laptopcomputer")
                    }
                }
            }
            .accessibilityIdentifier("assistant-picker-list")
            .navigationTitle("Choose Assistant")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") {
                        MobileHaptics.buttonTap()
                        onClose()
                    }
                }
            }
        }
    }

    private func assistantRow<Icon: View>(id: UUID?, name: String, @ViewBuilder icon: () -> Icon) -> some View {
        Button {
            onSelect(id?.uuidString ?? "")
        } label: {
            HStack(spacing: 8) {
                icon().frame(width: 28)
                Text(name).foregroundStyle(.primary)
                Spacer(minLength: 8)
                if selectedID == id {
                    Image(systemName: "checkmark")
                        .foregroundStyle(.tint)
                        .accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
        }
        .accessibilityAddTraits(selectedID == id ? .isSelected : [])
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

/// Pages pushed inside the agent actions sheet.
private enum MobileAgentPage: Hashable {
    case subagents, activity, memory, schedules, events, messages
}

/// One agent's ongoing conversation. Like the Mac's Agents tab it never ends:
/// every message continues the same thread, which the Mac shares too.
private struct MobileAgentConversationView: View {
    @EnvironmentObject private var state: MobileAppState
    let agent: AgentHubAgent
    /// An action picked in the agent actions sheet, performed here.
    @Binding var action: MobileAgentAction?
    let onShowActions: () -> Void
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
                    .agentMessageDeletion(enabled: state.isPaired) { deletion in
                        let peer = state.pairedDesktopPubkey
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
            if let desktop = state.activePairedDesktop, desktop.voiceCalls?.supports(.phone) == true,
               let sessionID, let session = state.sessionSummary(sessionID: sessionID),
               !session.isArchived, let provider = session.voiceProvider {
                ToolbarItem(placement: .topBarTrailing) {
                    MobileVoiceCallButton(target: .init(
                        conversation: .thread(projectID: session.projectId, sessionID: session.id,
                                              provider: provider, workspaceID: session.voiceWorkspaceID),
                        title: session.title, agentProfileID: agent.id
                    ), name: agent.profile.displayName, desktop: desktop)
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    MobileHaptics.buttonTap()
                    onShowActions()
                } label: {
                    Image(systemName: "ellipsis")
                }
                .accessibilityLabel("Agent actions")
                .accessibilityIdentifier("agent-actions-menu")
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
        case .viewScreen: state.showingAgentScreen = true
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
    let agentID: UUID
    let agentName: String
    let allowsViewingScreen: Bool
    let hasEvents: Bool
    let hasPhoneMessages: Bool
    let onAction: (MobileAgentAction) -> Void
    let onClose: () -> Void
    @State private var path: [MobileAgentPage] = []
    @State private var detent: PresentationDetent = .medium

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.agentID == rhs.agentID
            && lhs.agentName == rhs.agentName
            && lhs.allowsViewingScreen == rhs.allowsViewingScreen
            && lhs.hasEvents == rhs.hasEvents
            && lhs.hasPhoneMessages == rhs.hasPhoneMessages
    }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                Section {
                    actionRow("Edit Agent…", systemImage: "slider.horizontal.3", .edit)
                    actionRow("View Mac Screen", systemImage: "display", enabled: allowsViewingScreen, .viewScreen)
                    actionRow("Paired Macs", systemImage: "desktopcomputer", .pairedComputers)
                        .accessibilityIdentifier("agent-paired-macs")
                }
                Section {
                    pageRow("Subagents", systemImage: "person.2", .subagents)
                    pageRow("Activity", systemImage: "waveform.path.ecg", .activity)
                    pageRow("Memory", systemImage: "brain", .memory)
                    pageRow("Schedules", systemImage: "calendar.badge.clock", .schedules)
                    if hasEvents {
                        pageRow("Events", systemImage: "bell", .events)
                            .accessibilityIdentifier("agent-events")
                    }
                    if hasPhoneMessages {
                        pageRow("Messages from Agent", systemImage: "bell.badge", .messages)
                    }
                }
                Section {
                    actionRow("Clear All Messages…", systemImage: "trash", role: .destructive, .clearMessages)
                    actionRow("Delete Agent…", systemImage: "trash", role: .destructive, .delete)
                }
            }
            .accessibilityIdentifier("agent-actions-list")
            .navigationTitle(agentName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { doneButton }
            .navigationDestination(for: MobileAgentPage.self) { page in
                destination(page).toolbar { doneButton }
            }
        }
        .onChange(of: path) { _, path in
            if !path.isEmpty { detent = .large }
        }
        .presentationDetents([.medium, .large], selection: $detent)
        .presentationDragIndicator(.hidden)
        .interactiveDismissDisabled(true)
    }

    @ViewBuilder
    private func destination(_ page: MobileAgentPage) -> some View {
        switch page {
        case .subagents: MobileAgentJobsView(agentID: agentID, assignments: true)
        case .activity: MobileAgentJobsView(agentID: agentID)
        case .memory: MobileAgentMemoryView(agentID: agentID)
        case .schedules: MobileAgentSchedulesView(agentID: agentID)
        case .events: MobileAgentEventsView(agentID: agentID).navigationTitle("Events")
        case .messages: MobileAgentMessagesView(agentID: agentID)
        }
    }

    private var doneButton: some ToolbarContent {
        ToolbarItem(placement: .confirmationAction) {
            Button("Done") {
                MobileHaptics.buttonTap()
                onClose()
            }
        }
    }

    private func pageRow(_ title: LocalizedStringKey, systemImage: String, _ page: MobileAgentPage) -> some View {
        NavigationLink(value: page) {
            Label(title, systemImage: systemImage)
                .foregroundStyle(.primary)
        }
        .simultaneousGesture(TapGesture().onEnded { MobileHaptics.buttonTap() })
    }

    /// Plain-colored rows (no link tint); destructive rows keep the system red.
    private func actionRow(
        _ title: LocalizedStringKey,
        systemImage: String,
        role: ButtonRole? = nil,
        enabled: Bool = true,
        _ action: MobileAgentAction
    ) -> some View {
        Button(role: role) {
            MobileHaptics.buttonTap()
            onAction(action)
        } label: {
            if role == .destructive {
                Label(title, systemImage: systemImage)
            } else {
                Label(title, systemImage: systemImage)
                    .foregroundStyle(enabled ? .primary : .secondary)
            }
        }
        .disabled(!enabled)
    }
}

/// Shown until the agent's conversation exists; the first message starts it.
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
