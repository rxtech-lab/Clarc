import AgentManagementUI
import RxAgentManagement
import QuickLook
import RxCodeCore
import RxCodeChatKit
import SwiftUI

struct FlowcyCloudChatView: View {
    @Environment(FlowcyAgentState.self) private var agent
    @Environment(\.scenePhase) private var scenePhase

    private let initialConversation: CloudConversation

    init(conversation: CloudConversation) {
        initialConversation = conversation
    }

    private var conversation: CloudConversation {
        guard initialConversation.kind == "group" else { return initialConversation }
        return agent.cloudGroups.first { $0.id == initialConversation.id } ?? initialConversation
    }

    @Environment(MobileCloudState.self) private var cloud
    @State private var projects: [ProjectMentionSelection] = []
    private var mentionMembers: [CloudConversationMember] { conversation.mentionMembers(contacts: agent.cloudContacts) }
    @State private var prompt = ""
    @State private var draft = MobileAgentAttachmentDraft()
    @Environment(\.openURL) private var openURL
    @Environment(\.dismiss) private var dismiss
    @State private var showingActions = false
    @State private var pendingAction: AgentCapacity?
    @State private var editing: CloudAgentContact?
    @State private var confirmingArchive = false
    @State private var confirmingDiscard = false
    @State private var confirmingClear = false
    @State private var renamingGroup = false
    @State private var confirmingDeleteGroup = false
    @State private var replyQuote: String?
    @State private var replyToMessageID: String?
    @State private var action = FlowcyCloudAction()
    @State private var previewedFile: URL?
    @State private var tapbackError: String?

    private var connection: FlowcyCloudConnection {
        agent.activeCloudConversationID == conversation.id ? agent.cloudConnection : .idle
    }

    private var messages: [CloudMessage] { agent.cloudMessages[conversation.id] ?? [] }
    private var pending: FlowcyCloudPendingSend? { agent.pendingCloudSends[conversation.id] }
    private var livePoses: [String: String] {
        agent.activeCloudConversationID == conversation.id ? agent.cloudAgentPoses : [:]
    }
    private var isTyping: Bool {
        agent.cloudTypingConversations.contains(conversation.id)
            && !agent.cloudStoppedConversations.contains(conversation.id)
    }
    private var canSend: Bool {
        (conversation.kind == "group" || contact?.allows(.chat) == true) && !draft.isPreparing && pending == nil && connection != .revoked
            && draft.files.count <= 10 && prompt.utf16.count <= 32_000
    }
    private var contact: CloudAgentContact? {
        guard conversation.kind == "direct", let id = conversation.agentMembers.first?.memberId else { return nil }
        return agent.cloudContacts.first { $0.id == id }
    }

    private func managed(_ contact: CloudAgentContact) -> CloudAgent {
        var ops = AgentOperations()
        let available = connection != .revoked
        for feature in [AgentCapacity.editAgent, .archiveAgent, .clearMessages] {
            let enabled = available && (feature != .clearMessages || !messages.isEmpty)
            ops.register(feature, enabled: enabled) {
                pendingAction = feature
                showingActions = false
            }
        }
        if available {
            ops.registerCloudSessions { feature in
                if feature == .remoteDesktop {
                    pendingAction = .remoteDesktop
                    showingActions = false
                } else { startSession(feature, for: contact) }
            }
        }
        return contact.managedAgent(api: agent.cloudTransport as? CloudAgentClient, operations: ops,
                                    livePose: livePoses[contact.id])
    }

    private func startSession(_ feature: CloudAgentClient.LiveFeature, for contact: CloudAgentContact) {
        action.run("Opening session…") {
            let url = try await agent.manageCloudAgent { try await $0.liveSession(agentId: contact.id, feature: feature) }
            openURL(url)
        }
    }

    private func finishAction() {
        defer { pendingAction = nil }
        guard let pendingAction, let contact, managed(contact).enabled(pendingAction) else { return }
        switch pendingAction {
        case .editAgent: editing = contact
        case .clearMessages: confirmingClear = true
        case .archiveAgent: confirmingArchive = true
        case .remoteDesktop: startSession(.remoteDesktop, for: contact)
        default: break
        }
    }

    var body: some View {
        let projection = CloudMessageTranscriptAdapter.project(
            messages: messages,
            isGroup: conversation.kind == "group",
            cachedAttachmentPath: { agent.existingCloudAttachmentPath(for: $0) },
            showTyping: isTyping
        )
        VStack(spacing: 0) {
            Group {
                if connection == .revoked {
                    ContentUnavailableView("Chat Access Removed", systemImage: "lock",
                                           description: Text("You no longer have access to this conversation."))
                } else if projection.items.isEmpty && pending == nil {
                    if connection == .connecting {
                        ProgressView("Loading chat…")
                    } else {
                        ContentUnavailableView("No Messages", systemImage: "bubble.left.and.bubble.right",
                                               description: Text("Send a message to start the conversation."))
                    }
                } else {
                    transcript(projection: projection)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if connection != .revoked { composerBar }
        }
        .environment(\.cloudMentionNames, CloudChatMentions.names(members: mentionMembers, messages: messages))
        .onChange(of: cloud.projectSearchAccountID) { projects = [] }
        .overlayPreferenceValue(MobileAgentMentionPreference.self) { suggestions in
            if let suggestions {
                GeometryReader { proxy in
                    let available = proxy[suggestions.bounds].minY
                    if available > 0 {
                        AgentMentionMenu(matches: suggestions.matches, onSelect: suggestions.select)
                            .frame(maxWidth: 480)
                            .padding(.horizontal, 12)
                            .frame(maxWidth: .infinity, minHeight: available, maxHeight: available, alignment: .bottom)
                    }
                }
            }
        }
        .navigationTitle(contact == nil ? conversation.mobileTitle : "")
        .navigationBarBackButtonHidden(contact != nil)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if connection == .reconnecting {
                ToolbarItem(placement: .topBarTrailing) {
                    ProgressView().controlSize(.small).accessibilityLabel("Reconnecting…")
                }
                .sharedBackgroundVisibility(.hidden)
            }
            if let contact {
                ToolbarItem(placement: .topBarLeading) {
                    MobileAgentBackButton {
                        MobileHaptics.buttonTap()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .topBarLeading) {
                    MobileAgentTitleButton(name: contact.name, onOpen: { showingActions = true }) {
                        AgentManagementUI.AgentAvatarView(avatar: managed(contact).avatar,
                                                          activity: isTyping ? .working : .idle, size: 40)
                            .clipShape(Circle())
                    }
                }
                .sharedBackgroundVisibility(.hidden)
                if managed(contact).supports(.voiceChat) {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Voice Chat", systemImage: "phone", action: managed(contact).startVoiceChat)
                    }
                }
            } else if conversation.kind == "group" {
                if livePoses.values.contains(where: { $0 != "idle" }) {
                    ToolbarItem(placement: .topBarLeading) {
                        CloudGroupActivityAvatars(contacts: agent.cloudContacts, poses: livePoses,
                                                  api: agent.cloudTransport as? CloudAgentClient)
                    }
                    .sharedBackgroundVisibility(.hidden)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button("Rename Group…", systemImage: "pencil") {
                            MobileHaptics.buttonTap()
                            renamingGroup = true
                        }
                        .disabled(connection == .revoked)
                        Button("Clear All Messages…", systemImage: "trash", role: .destructive) {
                            MobileHaptics.buttonTap()
                            confirmingClear = true
                        }
                        .disabled(connection == .revoked || messages.isEmpty)
                        Button("Delete Group…", systemImage: "trash", role: .destructive) {
                            MobileHaptics.buttonTap()
                            confirmingDeleteGroup = true
                        }
                        .disabled(connection == .revoked)
                    } label: { Image(systemName: "ellipsis.circle") }
                    .accessibilityLabel("Group actions")
                    .accessibilityIdentifier("flowcy-group-actions")
                }
            }
        }
        .sheet(isPresented: $showingActions, onDismiss: finishAction) {
            if let contact {
                CloudAgentActionsSheet(contact: contact, base: managed(contact), close: { showingActions = false })
            }
        }
        .sheet(item: $editing) { contact in
            FlowcyNewCloudAgentSheet(editing: contact) { _ in }
        }
        .sheet(isPresented: $renamingGroup) {
            CloudGroupRenameSheet(name: conversation.title ?? "") { title in
                do {
                    try await agent.renameCloudGroup(conversation.id, title: title)
                    MobileHaptics.connected()
                } catch {
                    MobileHaptics.connectionError()
                    throw error
                }
            }
        }
        .confirmationDialog("Archive Agent?", isPresented: $confirmingArchive) {
            Button("Archive Agent", role: .destructive) {
                guard let contact, contact.allows(.archiveAgent) else { return }
                action.run("Archiving agent…") {
                    try await agent.manageCloudAgent { try await $0.deleteAgent(agentId: contact.id) }
                    await agent.loadCloudDirectory()
                    dismiss()
                }
            }
        }
        .confirmationDialog("Delete Group?", isPresented: $confirmingDeleteGroup, titleVisibility: .visible) {
            Button("Delete Group", role: .destructive) {
                action.run("Deleting group…") {
                    try await agent.deleteCloudGroup(conversation.id)
                    dismiss()
                }
            }
        } message: {
            Text("This permanently deletes the group and its message history.")
        }
        .task(id: scenePhase) {
            if scenePhase == .active {
                agent.subscribeCloudConversation(conversation.id)
            } else if scenePhase == .background {
                agent.unsubscribeCloudConversation(conversation.id)
            }
        }
        .onDisappear { agent.unsubscribeCloudConversation(conversation.id) }
        .onChange(of: agent.activeAccountID) {
            prompt = ""
            draft = MobileAgentAttachmentDraft()
            replyQuote = nil
            replyToMessageID = nil
            previewedFile = nil
            confirmingDiscard = false
            confirmingClear = false
            renamingGroup = false
            confirmingDeleteGroup = false
        }
        .confirmationDialog("Discard the unsent message?", isPresented: $confirmingDiscard, titleVisibility: .visible) {
            Button("Discard Message", role: .destructive) {
                MobileHaptics.buttonTap()
                agent.discardCloudMessage(in: conversation.id)
            }
        }
        .confirmClearingAgentMessages(isPresented: $confirmingClear, agentName: conversation.mobileTitle) {
            try await agent.clearCloudMessages(in: conversation.id)
        }
        .alert("Couldn’t React", isPresented: Binding(get: { tapbackError != nil }, set: { if !$0 { tapbackError = nil } })) {
            Button("OK", role: .cancel) { tapbackError = nil }
        } message: {
            Text(tapbackError ?? "")
        }
        .quickLookPreview($previewedFile)
        .mobileAttachmentFeedback(draft)
        .flowcyCloudFeedback(action)
    }

    private func transcript(projection: CloudTranscriptProjection) -> some View {
        var items = projection.items
        if let pending {
            items.append(.accessory(.init(id: pending.clientMessageID, kind: .custom, pendingUserMessageID: pending.id)))
        }
        return FlowcyCloudTranscript(
            items: items,
            messageImages: { _, path in
                AnyView(cloudImageView(for: path, projection: projection))
            }
        ) { accessory in
            if accessory.kind == .streamingIndicator && accessory.id == ChatTranscriptListItem.agentTypingAccessoryID {
                AgentTypingBubble()
            } else if let pending, pending.clientMessageID == accessory.id {
                pendingRow(pending)
            }
        }
        .environment(\.isAgentConversation, true)
        .cloudGroupAvatars(contacts: conversation.kind == "group" ? agent.cloudContacts : [],
                           api: agent.cloudTransport as? CloudAgentClient)
        .environment(\.agentConversationActions, conversationActions(projection: projection))
        .environment(\.openAgentAttachment, { info in
            guard let attachment = projection.attachmentByPath[info.path] else { return }
            MobileHaptics.buttonTap()
            previewedFile = try await agent.downloadCloudAttachment(attachment)
            MobileHaptics.connected()
        })
        .agentMessageDeletion(conversationID: conversation.id, wholeMessages: true, enabled: connection != .revoked) { deletion in
            guard let cloud = projection.messageByChatID[deletion.messageID] else { return }
            try await agent.deleteCloudMessage(cloud.id, in: conversation.id)
        }
    }

    @ViewBuilder
    private func cloudImageView(for path: String, projection: CloudTranscriptProjection) -> some View {
        if let attachment = projection.attachmentByPath[path] {
            let initialPath = FileManager.default.fileExists(atPath: path)
                ? path
                : agent.existingCloudAttachmentPath(for: attachment)
            CloudAttachmentImagePreview(
                attachment: attachment,
                initialLocalPath: initialPath,
                download: {
                    try await agent.downloadCloudAttachment(attachment)
                },
                onOpenSingle: { url in
                    MobileHaptics.buttonTap()
                    previewedFile = url
                }
            )
        } else {
            EmptyView()
        }
    }

    private func conversationActions(projection: CloudTranscriptProjection) -> AgentConversationActions {
        AgentConversationActions(
            reply: { bubbleText in
                MobileHaptics.buttonTap()
                withAnimation(.snappy(duration: 0.2)) {
                    replyQuote = AgentMessageMarkup.quote(bubbleText)
                    replyToMessageID = CloudMessageTranscriptAdapter.findCloudMessageID(
                        forText: bubbleText,
                        ownMessageID: nil,
                        messages: messages,
                        messageByChatID: projection.messageByChatID
                    )
                }
            },
            react: { tapback, bubbleText, ownMessageID in
                MobileHaptics.buttonTap()
                let formatted = AgentMessageMarkup.tapback(tapback, on: bubbleText, ownMessageID: ownMessageID)
                let reaction = tapback?.rawValue ?? "remove"
                let quote = AgentMessageMarkup.quote(bubbleText)
                let targetID = CloudMessageTranscriptAdapter.findCloudMessageID(
                    forText: bubbleText,
                    ownMessageID: ownMessageID,
                    messages: messages,
                    messageByChatID: projection.messageByChatID
                )
                Task {
                    do {
                        try await agent.sendCloudTapback(
                            reaction: reaction,
                            message: quote,
                            targetMessageID: targetID,
                            ownMessageID: ownMessageID?.uuidString,
                            formattedText: formatted,
                            in: conversation.id
                        )
                    } catch {
                        MobileHaptics.connectionError()
                        tapbackError = error.localizedDescription
                    }
                }
            }
        )
    }

    private func pendingRow(_ pending: FlowcyCloudPendingSend) -> some View {
        let outgoing = pending.mobileTranscriptMessage
        return VStack(alignment: .trailing, spacing: 4) {
            AgentConversationBubble(message: outgoing, layout: AgentBubbleLayout(startsRun: false))
            switch pending.phase {
            case .uploading:
                let sent = pending.uploadedAttachmentIDs.count
                let total = pending.files.count
                ProgressView(value: Double(sent), total: Double(max(1, total))) {
                    Text("Uploading \(sent) of \(total) attachments")
                }
                .frame(maxWidth: 200)
            case .sending:
                EmptyView()
            case .failed(let error):
                Text(error).foregroundStyle(.red)
                HStack {
                    Button("Discard", role: .destructive) {
                        MobileHaptics.buttonTap()
                        confirmingDiscard = true
                    }
                    Button("Retry") {
                        MobileHaptics.buttonTap()
                        agent.retryCloudMessage(in: conversation.id)
                    }
                }
                .buttonStyle(.borderless)
            }
        }
        .font(.caption)
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private var composerBar: some View {
        VStack(spacing: 6) {
            if let replyQuote {
                AgentReplyComposerPreview(quote: replyQuote) {
                    MobileHaptics.buttonTap()
                    withAnimation(.snappy(duration: 0.2)) {
                        self.replyQuote = nil
                        self.replyToMessageID = nil
                    }
                }
                .padding(.horizontal, 16)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            MobileInputBar(
                text: $prompt, isStreaming: false, onSend: { _ in sendPrompt() }, onStop: {},
                canSendWithoutText: !draft.files.isEmpty, clearsTextOnSend: false,
                attachmentDraft: draft,
                projectSearchAccountID: cloud.projectSearchAccountID,
                selectedProjectMentions: $projects, cloudMembers: mentionMembers,
                sendEnabled: canSend, fieldIdentifier: "flowcy-agent-composer", sendIdentifier: "flowcy-agent-send"
            )
        }
        .animation(.snappy(duration: 0.2), value: replyQuote)
    }

    private func sendPrompt() {
        guard canSend else { return }
        let mentions = CloudChatMentions(text: prompt, members: mentionMembers, projects: projects,
                                         accountID: cloud.projectSearchAccountID)
        guard agent.sendCloudMessage(
            prompt,
            files: draft.files,
            mentionedAgentIDs: mentions.agentIDs, projects: mentions.projects,
            replyToMessageID: replyToMessageID,
            replyQuote: replyQuote,
            in: conversation.id
        ) else { return }
        prompt = ""
        projects = []
        draft.files.removeAll()
        replyQuote = nil
        replyToMessageID = nil
    }
}

struct FlowcyCloudTranscript<AccessoryContent: View>: View {
    let items: [ChatTranscriptListItem]
    var messageImages: ((ChatMessage, String) -> AnyView)? = nil
    @ViewBuilder var accessoryContent: (ChatTranscriptAccessory) -> AccessoryContent
    @State private var scrollToLatest = true
    @State private var isFollowingLatestTurn = true

    var body: some View {
        MobileTranscriptList(
            items: [.accessory(.init(id: "mobile-top-padding", kind: .topPadding))] + items
                + [.accessory(.init(id: "mobile-bottom-spacer", kind: .custom))],
            shouldScrollToBottom: scrollToLatest,
            isAtBottom: $isFollowingLatestTurn,
            accessibilityIdentifier: "flowcy-agent-transcript",
            messageImages: messageImages
        ) { accessory in
            if accessory.id == "mobile-bottom-spacer" {
                Color.clear.frame(height: MobileTranscriptLayout.agentTail)
            } else {
                accessoryContent(accessory)
            }
        }
        .environment(\.showsTranscriptMessageSlider, false)
        .mobileDismissesKeyboardOnScroll(.interactively)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            try? await Task.sleep(for: .milliseconds(50))
            if !Task.isCancelled { scrollToLatest = false }
        }
    }
}

extension CloudMessage {
    var hasVisibleCloudContent: Bool {
        !isDeleted && (!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty || showUIPayload != nil)
    }

    var outgoingTranscriptID: UUID? {
        guard senderType == "user" else { return nil }
        return clientMessageId.flatMap(UUID.init(uuidString:)) ?? UUID(uuidString: id)
    }

    var mobileTranscriptMessage: ChatMessage {
        var message = ChatMessage(
            id: CloudMessageTranscriptAdapter.chatMessageID(for: self),
            role: senderType == "user" ? .user : .assistant,
            blocks: text.isEmpty ? [] : [.text(text, id: id + "-text")],
            timestamp: createdDate
        )
        message.attachmentPaths = attachments.map {
            AttachmentInfo(name: $0.filename, path: CloudMessageTranscriptAdapter.attachmentPath(for: $0.id),
                           type: $0.contentType.hasPrefix("image/") ? "image" : "file")
        }
        return message
    }
}

extension FlowcyCloudPendingSend {
    var mobileTranscriptMessage: ChatMessage {
        let displayText = replyQuote.map { AgentMessageMarkup.reply(to: $0, text: text) } ?? text
        var message = ChatMessage(id: id, role: .user,
                                  blocks: displayText.isEmpty ? [] : [.text(displayText, id: clientMessageID + "-text")])
        message.attachmentPaths = files.map {
            AttachmentInfo(name: $0.name, path: $0.url.path, type: $0.thumbnail == nil ? "file" : "image")
        }
        return message
    }
}

private struct CloudAgentActionsSheet: View {
    @Environment(FlowcyAgentState.self) private var state
    let contact: CloudAgentContact
    let base: CloudAgent
    let close: () -> Void
    @State private var path: [AgentCapacity] = []
    @State private var needsSetup = false

    private var managed: CloudAgent {
        var ops = base.operations
        for feature in [AgentCapacity.setup, .events, .memory, .schedules, .notebook, .email, .mcp] {
            if feature == .setup && !needsSetup { continue }
            ops.register(feature) { path.append(feature) }
        }
        return contact.managedAgent(api: state.cloudTransport as? CloudAgentClient, operations: ops)
    }

    var body: some View {
        AgentActionsSheet(agent: managed, path: $path, close: close) {
            EmptyView()
        } destination: { feature in
            if feature == .events, let api = state.cloudTransport as? CloudAgentClient {
                CloudAgentEventsView(agent: contact, api: api)
            } else if feature == .mcp, let api = state.cloudTransport as? CloudAgentClient {
                CloudToolsMarketplace(agent: state.cloudContacts.first { $0.id == contact.id } ?? contact,
                                      api: api, onUpdated: state.loadCloudDirectory)
            } else {
                CloudAgentResourcePage(contact: contact, feature: feature)
            }
        }
        .task(id: contact) {
            needsSetup = await contact.needsSetup(using: state.cloudTransport as? CloudAgentClient)
        }
    }
}

private struct CloudAgentResourcePage: View {
    struct Entry: Identifiable {
        let id: String
        let title: String
        let detail: String
    }

    @Environment(FlowcyAgentState.self) private var state
    let contact: CloudAgentContact
    let feature: AgentCapacity
    @State private var entries: [Entry]?
    @State private var error: String?

    var body: some View {
        Group {
            if let error {
                ContentUnavailableView {
                    Label("Couldn’t Load Data", systemImage: "exclamationmark.triangle")
                } description: { Text(error) } actions: {
                    Button("Retry") { MobileHaptics.buttonTap(); Task { await load() } }
                }
            } else if let entries, !entries.isEmpty {
                List(entries) { entry in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(entry.title).font(.headline)
                        MarkdownContentView(text: entry.detail)
                    }
                }
                .refreshable { await load() }
            } else if entries != nil {
                ContentUnavailableView("No Items", systemImage: feature.presentation.symbol)
            } else { ProgressView() }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle(LocalizedStringKey(feature.presentation.title))
        .task(id: contact.id) { await load() }
    }

    private func load() async {
        error = nil
        let id = contact.id
        do {
            entries = try await state.manageCloudAgent { api -> [Entry] in
                switch feature {
                case .setup:
                    return try await api.setup(agentId: id).steps.map {
                        Entry(id: $0.id, title: $0.title, detail: $0.statusLabel + "\n\n" + $0.description)
                    }
                case .memory:
                    return try await api.memories(agentId: id).map {
                        Entry(id: $0.id, title: $0.key ?? $0.scope, detail: $0.content)
                    }
                case .schedules:
                    return try await api.schedules(agentId: id).map {
                        Entry(id: $0.id, title: $0.title, detail: $0.prompt)
                    }
                case .notebook:
                    return try await api.notebookCollections(agentId: id).map {
                        Entry(id: $0.id, title: $0.collection, detail: String(localized: "\($0.count) documents"))
                    }
                case .email:
                    return try await api.emails(agentId: id).map {
                        Entry(id: $0.id, title: $0.subject, detail: $0.textBody ?? $0.status)
                    }
                default: throw CloudAgentClientError.invalidResponse
                }
            }
        } catch is CancellationError {
        } catch { self.error = error.localizedDescription }
    }
}
