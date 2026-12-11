import QuickLook
import RxCodeCore
import RxCodeChatKit
import SwiftUI

struct FlowcyCloudChatView: View {
    @Environment(FlowcyAgentState.self) private var agent
    @Environment(\.scenePhase) private var scenePhase

    let conversation: CloudConversation

    @State private var prompt = ""
    @State private var promptSelection: TextSelection?
    @State private var voiceSession = MobileVoiceInputSession()
    @State private var draft = MobileAgentAttachmentDraft()
    @State private var composerFocused = false
    @State private var showingMentions = false
    @State private var confirmingStop = false
    @State private var confirmingDiscard = false
    @State private var confirmingClear = false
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
    private var isTyping: Bool {
        agent.cloudTypingConversations.contains(conversation.id)
            && !agent.cloudStoppedConversations.contains(conversation.id)
    }
    private var canSend: Bool {
        !draft.isPreparing && pending == nil && connection != .revoked
            && draft.files.count <= 10 && prompt.utf16.count <= 32_000
    }
    private var hasDraft: Bool {
        !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !draft.files.isEmpty
    }

    var body: some View {
        let projection = CloudMessageTranscriptAdapter.project(
            messages: messages,
            isGroup: conversation.kind == "group",
            cachedAttachmentPath: { agent.existingCloudAttachmentPath(for: $0) },
            showTyping: isTyping
        )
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
        .navigationTitle(conversation.mobileTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("Stop Exchange", systemImage: "stop.circle") {
                        MobileHaptics.buttonTap()
                        confirmingStop = true
                    }
                    .disabled(connection == .revoked || agent.cloudStoppedConversations.contains(conversation.id))
                    Button("Clear All Messages…", systemImage: "trash", role: .destructive) {
                        MobileHaptics.buttonTap()
                        confirmingClear = true
                    }
                    .disabled(connection == .revoked || messages.isEmpty)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityIdentifier("flowcy-stop-exchange")
            }
        }
        .safeAreaBar(edge: .bottom) {
            if connection != .revoked { composerBar }
        }
        .overlay(alignment: .top) {
            if connection == .reconnecting {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Reconnecting…").font(.footnote)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(.regularMaterial, in: Capsule())
                .padding(.top, 8)
            }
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
            confirmingStop = false
            confirmingDiscard = false
            confirmingClear = false
        }
        .confirmationDialog("Stop this exchange?", isPresented: $confirmingStop, titleVisibility: .visible) {
            Button("Stop Exchange", role: .destructive) {
                action.run("Stopping exchange…") { try await agent.stopCloudExchange(conversationID: conversation.id) }
            }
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
        .confirmationDialog("Mention Agent", isPresented: $showingMentions, titleVisibility: .visible) {
            ForEach(conversation.agentMembers) { member in
                Button(member.name) {
                    MobileHaptics.buttonTap()
                    let separator = prompt.isEmpty || prompt.last?.isWhitespace == true ? "" : " "
                    prompt += separator + "@" + (member.slug ?? member.name) + " "
                    composerFocused = true
                }
            }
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
        .environment(\.agentConversationActions, conversationActions(projection: projection))
        .environment(\.openAgentAttachment, { info in
            guard let attachment = projection.attachmentByPath[info.path] else { return }
            MobileHaptics.buttonTap()
            previewedFile = try await agent.downloadCloudAttachment(attachment)
            MobileHaptics.connected()
        })
        .agentMessageDeletion(enabled: connection != .revoked) { deletion in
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
                ProgressView("Sending…").controlSize(.small)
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
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            HStack(alignment: .bottom, spacing: 8) {
                if voiceSession.isPresented {
                    MobileVoiceCancelButton { prompt = voiceSession.discard() }
                        .transition(.move(edge: .leading).combined(with: .opacity))
                } else {
                    MobileAgentAttachmentMenu(draft: draft)
                }
                composer
                if !conversation.agentMembers.isEmpty && !voiceSession.isPresented {
                    MobileComposerSideButton(title: "Mention Agent", systemImage: "at") {
                        MobileHaptics.buttonTap()
                        showingMentions = true
                    }
                }
            }
        }
        .animation(.easeInOut(duration: 0.15), value: hasDraft)
        .animation(.spring(duration: 0.35, bounce: 0.15), value: voiceSession.mode)
        .mobileVoiceInput(session: voiceSession, text: $prompt)
        .onChange(of: voiceSession.mode) { _, mode in
            if mode != .idle { composerFocused = false }
        }
        .frame(maxWidth: 820)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .mobileKeyboardAvoidanceFallback(isActive: composerFocused)
    }

    // The same message capsule and voice controls used by paired agent chats.
    private var composer: some View {
        Group {
            switch voiceSession.mode {
            case .idle:
                MobileAttachmentComposerContent(draft: draft) {
                    HStack(alignment: .bottom, spacing: 8) {
                        MobileMentionTextField(
                            placeholder: String(localized: "Message…"),
                            text: $prompt, selection: $promptSelection, mentions: [],
                            isFocused: $composerFocused, accessibilityIdentifier: "flowcy-agent-composer"
                        )
                        .padding(.vertical, 7)
                        if hasDraft {
                            MobileComposerButton("Send", systemImage: "arrow.up", style: .accent, action: sendPrompt)
                                .disabled(!canSend)
                                .accessibilityIdentifier("flowcy-agent-send")
                                .transition(.scale.combined(with: .opacity))
                        } else {
                            MobileVoiceMicButton(text: $prompt, session: voiceSession)
                                .transition(.scale.combined(with: .opacity))
                        }
                    }
                }
                .transition(.blurReplace)
            case .recording:
                MobileVoiceRecordingContent(session: voiceSession)
                    .transition(.blurReplace)
            case .review:
                MobileVoiceReviewContent(session: voiceSession, canSend: canSend) {
                    prompt = voiceSession.draft
                    voiceSession.endReview()
                    sendPrompt()
                } onEdit: {
                    prompt = voiceSession.draft
                    voiceSession.endReview()
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(250))
                        composerFocused = true
                    }
                }
                .transition(.blurReplace)
            }
        }
        .padding(.leading, 6)
        .padding(.trailing, 6)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, minHeight: 48)
        .glassEffect(.regular, in: .rect(cornerRadius: 24))
    }

    private func sendPrompt() {
        guard canSend else { return }
        let mentions = conversation.agentMembers.filter { $0.isMentioned(in: prompt) }.map(\.memberId)
        guard agent.sendCloudMessage(
            prompt,
            files: draft.files,
            mentionedAgentIDs: mentions,
            replyToMessageID: replyToMessageID,
            replyQuote: replyQuote,
            in: conversation.id
        ) else { return }
        MobileHaptics.buttonTap()
        prompt = ""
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
        ChatTranscriptList(
            items: [.accessory(.init(id: "flowcy-top-padding", kind: .topPadding))] + items,
            shouldScrollToBottom: scrollToLatest,
            isAtBottom: $isFollowingLatestTurn,
            rowPadding: EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16),
            accessibilityIdentifier: "flowcy-agent-transcript",
            messageImages: messageImages
        ) { accessory in
            if accessory.kind == .topPadding {
                Color.clear.frame(height: 16)
            } else {
                accessoryContent(accessory)
            }
        }
        .environment(\.showsTranscriptMessageSlider, false)
        .mobileDismissesKeyboardOnScroll(.interactively)
        .frame(maxWidth: 820)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.bottom, 16)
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

extension CloudConversationMember {
    func isMentioned(in text: String) -> Bool {
        [slug, name].compactMap { $0 }.contains { alias in
            let escaped = NSRegularExpression.escapedPattern(for: alias)
            return text.range(of: "(?<![\\p{L}\\p{N}_.+-])@\(escaped)(?![\\p{L}\\p{N}_-])",
                              options: [.regularExpression, .caseInsensitive]) != nil
        }
    }
}
