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
    @State private var action = FlowcyCloudAction()
    @State private var previewedFile: URL?

    private var connection: FlowcyCloudConnection {
        agent.activeCloudConversationID == conversation.id ? agent.cloudConnection : .idle
    }

    private var messages: [CloudMessage] { agent.cloudMessages[conversation.id] ?? [] }
    private var pending: FlowcyCloudPendingSend? { agent.pendingCloudSends[conversation.id] }
    private var canSend: Bool {
        !draft.isPreparing && pending == nil && connection != .revoked
            && draft.files.count <= 10 && prompt.utf16.count <= 32_000
    }
    private var hasDraft: Bool {
        !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !draft.files.isEmpty
    }

    var body: some View {
        Group {
            if connection == .revoked {
                ContentUnavailableView("Chat Access Removed", systemImage: "lock",
                                       description: Text("You no longer have access to this conversation."))
            } else if messages.isEmpty && pending == nil {
                if connection == .connecting {
                    ProgressView("Loading chat…")
                } else {
                    ContentUnavailableView("No Messages", systemImage: "bubble.left.and.bubble.right",
                                           description: Text("Send a message to start the conversation."))
                }
            } else {
                transcript
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle(conversation.mobileTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Stop Exchange", systemImage: "stop.circle") {
                    MobileHaptics.buttonTap()
                    confirmingStop = true
                }
                .disabled(connection == .revoked || agent.cloudStoppedConversations.contains(conversation.id))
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
            previewedFile = nil
            confirmingStop = false
            confirmingDiscard = false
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
        .quickLookPreview($previewedFile)
        .onChange(of: previewedFile) { previous, _ in
            if let previous { try? FileManager.default.removeItem(at: previous.deletingLastPathComponent()) }
        }
        .mobileAttachmentFeedback(draft)
        .flowcyCloudFeedback(action)
    }

    private var transcript: some View {
        let visible = messages.filter(\.hasVisibleCloudContent)
        let messageRows = Dictionary(visible.map { ($0.id, $0) }, uniquingKeysWith: { _, newest in newest })
        var items = visible.map { message in
            ChatTranscriptListItem.accessory(ChatTranscriptAccessory(
                id: message.id, kind: .custom, pendingUserMessageID: message.outgoingTranscriptID
            ))
        }
        if let pending {
            items.append(.accessory(.init(id: pending.clientMessageID, kind: .custom, pendingUserMessageID: pending.id)))
        }
        return FlowcyCloudTranscript(items: items) { item in
            if let message = messageRows[item.id] {
                messageRow(message)
            } else if let pending, pending.clientMessageID == item.id {
                pendingRow(pending)
            }
        }
    }

    private func messageRow(_ message: CloudMessage) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if message.senderType != "user" {
                Text(message.senderName.isEmpty ? String(localized: "Agent") : message.senderName)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 14)
                    .accessibilityIdentifier("flowcy-cloud-sender-name")
            }
            AgentConversationBubble(message: message.mobileTranscriptMessage,
                                    layout: AgentBubbleLayout(startsRun: false))
                .environment(\.openAgentAttachment, { attachment in
                    guard let file = message.attachments.first(where: { "cloud-attachment:" + $0.id == attachment.path }) else { return }
                    MobileHaptics.buttonTap()
                    previewedFile = try await agent.downloadCloudAttachment(file)
                    MobileHaptics.connected()
                })
        }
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
        guard agent.sendCloudMessage(prompt, files: draft.files, mentionedAgentIDs: mentions, in: conversation.id) else { return }
        MobileHaptics.buttonTap()
        prompt = ""
        draft.files.removeAll()
    }
}

struct FlowcyCloudTranscript<AccessoryContent: View>: View {
    let items: [ChatTranscriptListItem]
    @ViewBuilder var accessoryContent: (ChatTranscriptAccessory) -> AccessoryContent
    @State private var scrollToLatest = true
    @State private var isFollowingLatestTurn = true

    var body: some View {
        ChatTranscriptList(
            items: [.accessory(.init(id: "flowcy-top-padding", kind: .topPadding))] + items,
            shouldScrollToBottom: scrollToLatest,
            isAtBottom: $isFollowingLatestTurn,
            rowPadding: EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16),
            accessibilityIdentifier: "flowcy-agent-transcript"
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
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty
    }

    var outgoingTranscriptID: UUID? {
        guard senderType == "user" else { return nil }
        return clientMessageId.flatMap(UUID.init(uuidString:)) ?? UUID(uuidString: id)
    }

    var mobileTranscriptMessage: ChatMessage {
        var message = ChatMessage(
            id: outgoingTranscriptID ?? UUID(uuidString: id) ?? FlowcyConversation.migratedID(forAccount: "message-" + id),
            role: senderType == "user" ? .user : .assistant,
            blocks: text.isEmpty ? [] : [.text(text, id: id + "-text")]
        )
        message.attachmentPaths = attachments.map {
            AttachmentInfo(name: $0.filename, path: "cloud-attachment:" + $0.id,
                           type: $0.contentType.hasPrefix("image/") ? "image" : "file")
        }
        return message
    }
}

extension FlowcyCloudPendingSend {
    var mobileTranscriptMessage: ChatMessage {
        var message = ChatMessage(id: id, role: .user,
                                  blocks: text.isEmpty ? [] : [.text(text, id: clientMessageID + "-text")])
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
