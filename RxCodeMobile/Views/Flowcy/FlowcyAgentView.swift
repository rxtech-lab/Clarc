import RxCodeCore
import RxCodeChatKit
import SwiftUI

struct FlowcyAgentView: View {
    @Environment(FlowcyAgentState.self) private var agent
    @Environment(FlowcyToolsState.self) private var tools
    @Environment(MobileCloudState.self) private var cloud
    @State private var prompt = ""
    @State private var promptSelection: TextSelection?
    @State private var selectedProjectMentions: [ProjectMentionSelection] = []
    @State private var showingModels = false
    @State private var showingConversations = false
    @State private var presentedCardDetail: MobileCardDetailTarget?
    @Environment(\.scenePhase) private var scenePhase
    @State private var voiceSession = MobileVoiceInputSession()
    @State private var composerFocused = false
    @State private var confirmingNewChat = false
    @State private var scrollToLatest = true
    @State private var isFollowingLatestTurn = true

    private static let transcriptTopPadding: CGFloat = 16
    private static let transcriptBottomClearance: CGFloat = 40

    private var visibleMessages: [FlowcyChatMessage] {
        agent.messages.filter { message in
            if message.role == "user" { return true }
            guard message.role != "tool" else { return false }
            return !message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !(message.toolCalls ?? []).isEmpty
        }
    }

    private var waitingForVisibleOutput: Bool {
        guard agent.isStreaming, agent.pendingTool == nil else { return false }
        guard let last = agent.messages.last else { return true }
        if last.role == "user" { return true }
        return last.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (last.toolCalls ?? []).isEmpty
    }

    var body: some View {
        @Bindable var agent = agent
        Group {
            if agent.messages.isEmpty {
                ContentUnavailableView("Flowcy Agent", systemImage: "sparkles", description: Text("Ask about your projects, issues, and builds. Flowcy uses your signed-in account to access tools."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                transcript
            }
        }
        .jsonUIMiniAppPresentation()
        .environment(\.onJSONUIAction) { action in
            MobileHaptics.buttonTap()
            presentedCardDetail = MobileCardDetailTarget(
                action: action,
                scope: .flowcyAccount,
                scopeID: agent.activeAccountID
            )
        }
        .sheet(item: $presentedCardDetail) { target in
            MobileCardDetailSheet(target: target, currentAccountID: agent.activeAccountID) {
                presentedCardDetail = nil
            }
        }
        .sheet(isPresented: $showingConversations) {
            NavigationStack {
                Group {
                    if agent.conversations.isEmpty {
                        ContentUnavailableView("No Chats", systemImage: "bubble.left.and.bubble.right", description: Text("Start a new conversation with Flowcy."))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        List {
                            ForEach(agent.conversations) { conversation in
                                Button {
                                    MobileHaptics.buttonTap()
                                    agent.selectConversation(conversation.id)
                                    showingConversations = false
                                } label: {
                                    HStack {
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(conversation.displayTitle)
                                                .foregroundStyle(.primary)
                                                .lineLimit(1)
                                            Text(conversation.updatedAt.formatted(date: .abbreviated, time: .shortened))
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        if conversation.id == agent.activeConversationID {
                                            Image(systemName: "checkmark")
                                                .foregroundStyle(.tint)
                                        }
                                    }
                                }
                                .swipeActions(edge: .trailing) {
                                    if agent.conversations.count > 1 {
                                        Button("Delete", role: .destructive) {
                                            MobileHaptics.buttonTap()
                                            agent.deleteConversation(conversation.id)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .navigationTitle("Chats")
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("New Chat", systemImage: "square.and.pencil") {
                            isFollowingLatestTurn = true
                            agent.newChat()
                            showingConversations = false
                        }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { showingConversations = false }
                    }
                }
            }
            .mobileSheetPresentation([.medium, .large])
        }
        .task(id: agent.activeAccountID) {
            await agent.syncPendingOutcomes()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                Task { await agent.syncPendingOutcomes() }
            }
        }
        .navigationTitle("Agent")
        .sheet(isPresented: $showingModels) {
            NavigationStack {
                Group {
                    if agent.loadingModels {
                        ProgressView("Loading models…")
                    } else if let error = agent.modelError {
                        ContentUnavailableView { Label("Unable to Load Models", systemImage: "exclamationmark.triangle") } description: { Text(error) } actions: {
                            Button("Retry") { Task { await agent.loadModels() } }
                        }
                    } else if agent.models.isEmpty {
                        ContentUnavailableView("No Cloud Models", systemImage: "cloud", description: Text("An administrator must enable models in Flowcy settings."))
                    } else {
                        List {
                            Button("Server Default") { agent.selectedModelID = nil; MobileHaptics.buttonTap(); showingModels = false }
                            ForEach(agent.models) { model in
                                Button { agent.selectedModelID = model.id; MobileHaptics.buttonTap(); showingModels = false } label: {
                                    HStack {
                                        VStack(alignment: .leading) { Text(model.alias); Text(model.id).font(.caption).foregroundStyle(.secondary) }
                                        Spacer()
                                        if agent.selectedModelID == model.id { Image(systemName: "checkmark") }
                                    }
                                }
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .navigationTitle("Flowcy Cloud Models")
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showingModels = false } } }
                .task { await agent.loadModels() }
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Cloud Model", systemImage: "cloud") { showingModels = true; MobileHaptics.buttonTap() }
                    .disabled(agent.isStreaming)
            }
            ToolbarItemGroup(placement: .topBarLeading) {
                Button("Chats", systemImage: "clock.arrow.circlepath") {
                    MobileHaptics.buttonTap()
                    showingConversations = true
                }
                .accessibilityIdentifier("flowcy-agent-chats")
                Button("New Chat", systemImage: "square.and.pencil") { confirmingNewChat = true }
                    .accessibilityIdentifier("flowcy-agent-new-chat")
            }
        }
        .confirmationDialog("Start a new chat?", isPresented: $confirmingNewChat, titleVisibility: .visible) {
            Button("New Chat") {
                isFollowingLatestTurn = true
                agent.newChat()
            }
        }
        .safeAreaBar(edge: .bottom) {
            HStack(alignment: .bottom, spacing: 8) {
                if voiceSession.isPresented {
                    MobileVoiceCancelButton { prompt = voiceSession.discard() }
                        .transition(.move(edge: .leading).combined(with: .opacity))
                }
                composer
                    .frame(maxWidth: .infinity)
                    .projectMentionSuggestions(
                        text: $prompt,
                        selection: $promptSelection,
                        selectedMentions: $selectedProjectMentions,
                        cloudAccountID: cloud.projectSearchAccountID,
                        isEnabled: composerFocused && voiceSession.mode == .idle
                    )
                if agent.isStreaming {
                    MobileComposerSideButton(title: "Cancel", systemImage: "stop.fill", tint: .red) {
                        agent.cancel()
                        MobileHaptics.buttonTap()
                    }
                    .transition(.scale.combined(with: .opacity))
                }
            }
            .animation(.easeInOut(duration: 0.15), value: agent.isStreaming)
            .animation(.snappy(duration: 0.2), value: prompt.isEmpty)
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
        .mobileProjectMentionOverlay()
        .alert("Could Not Complete Chat", isPresented: Binding(get: { agent.error != nil }, set: { if !$0 { agent.error = nil } })) {
            Button("OK", role: .cancel) { agent.error = nil }
        } message: { Text(agent.error ?? "") }
        .overlay(alignment: .top) {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                if agent.canRetry || !agent.canSubmit(at: context.date) {
                    VStack(spacing: 8) {
                        Text("Flowcy is rate limited").font(.headline)
                        if let date = agent.retryAt, context.date < date {
                            Text("Retry available at \(date.formatted(date: .omitted, time: .standard))").font(.caption)
                        } else if agent.retryAt == nil {
                            Text("No retry time was provided. Wait before retrying.").font(.caption)
                        }
                        if agent.canRetry {
                            Button("Retry Response") {
                                MobileHaptics.buttonTap()
                                agent.retry(tools: tools, cloud: cloud)
                            }
                            .disabled(agent.isStreaming || !agent.canSubmit(at: context.date))
                            .accessibilityIdentifier("flowcy-agent-retry")
                        }
                    }
                    .padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                    .padding()
                }
            }
        }
        .sheet(item: $agent.pendingTool, onDismiss: { agent.approve(false) }) { pending in
            NavigationStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        Text("Allow \(pending.tool.name)?").font(.title2.bold())
                        MarkdownContentView(text: pending.tool.description ?? "This tool can change your workspace.")
                        MarkdownContentView(text: argumentsMarkdown(pending.arguments))
                    }.padding()
                }
                .navigationTitle("Confirm Tool Action")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Deny") { agent.approve(false) } }
                    ToolbarItem(placement: .confirmationAction) { Button("Allow") { agent.approve(true) } }
                }
            }.mobileSheetPresentation()
        }
    }

    /// iMessage-style capsule shared with connected chat; voice recording and review replace the text field.
    private var composer: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let canSubmit = !agent.isStreaming && agent.canSubmit(at: context.date)
            Group {
                switch voiceSession.mode {
                case .idle:
                    HStack(alignment: .bottom, spacing: 8) {
                        MobileMentionTextField(
                            placeholder: String(localized: "Message Flowcy…"),
                            text: $prompt,
                            selection: $promptSelection,
                            mentions: selectedProjectMentions,
                            isFocused: $composerFocused,
                            accessibilityIdentifier: "flowcy-agent-composer"
                        )
                        .padding(.vertical, 7)
                        if prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            MobileVoiceMicButton(text: $prompt, session: voiceSession)
                                .transition(.scale.combined(with: .opacity))
                        } else {
                            MobileComposerButton("Send", systemImage: "arrow.up", style: .accent) {
                                MobileHaptics.buttonTap()
                                sendPrompt()
                            }
                            .disabled(!canSubmit)
                            .accessibilityIdentifier("flowcy-agent-send")
                            .transition(.scale.combined(with: .opacity))
                        }
                    }
                    .transition(.blurReplace)
                case .recording:
                    MobileVoiceRecordingContent(session: voiceSession)
                        .transition(.blurReplace)
                case .review:
                    MobileVoiceReviewContent(session: voiceSession, canSend: canSubmit) {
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
        }
        .padding(.leading, 18)
        .padding(.trailing, 6)
        .padding(.vertical, 6)
        .frame(minHeight: 48)
        .glassEffect(.regular, in: .rect(cornerRadius: 24))
    }

    private func sendPrompt() {
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !agent.isStreaming, agent.canSubmit() else { return }
        let reconciled = ProjectMentionMatcher.reconcileSelections(selectedProjectMentions, in: text)
        prompt = ""
        selectedProjectMentions = []
        agent.send(text, referencedProjects: reconciled, tools: tools, cloud: cloud)
        isFollowingLatestTurn = true
        scrollToLatest = true
    }

    private var transcript: some View {
        let conversationID = agent.activeConversationID
        let items = [.accessory(.init(id: "flowcy-top-padding", kind: .topPadding))]
            + visibleMessages.map(transcriptMessage)
            + (waitingForVisibleOutput ? [.accessory(.init(id: "flowcy-thinking", kind: .streamingIndicator))] : [])
        return ChatTranscriptList(
            items: items,
            isStreaming: agent.isStreaming,
            shouldScrollToBottom: scrollToLatest,
            isAtBottom: $isFollowingLatestTurn,
            rowPadding: EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16),
            accessibilityIdentifier: "flowcy-agent-transcript"
        ) { accessory in
            if accessory.kind == .topPadding {
                Color.clear.frame(height: Self.transcriptTopPadding)
            } else if accessory.kind == .streamingIndicator {
                MobileStreamingIndicator()
                    .fixedSize(horizontal: true, vertical: true)
                    .padding(.horizontal, 14)
                    .background(ClaudeTheme.surfacePrimary, in: Capsule())
                    .accessibilityIdentifier("flowcy-agent-streaming-indicator")
            }
        }
        .agentMessageDeletion { deletion in
            try agent.deleteMessage(deletion.messageID, in: conversationID)
        }
        .environment(\.showsTranscriptMessageSlider, false)
        .mobileDismissesKeyboardOnScroll(.interactively)
        .frame(maxWidth: 820)
        .frame(maxWidth: .infinity)
        .padding(.bottom, Self.transcriptBottomClearance)
        .id(agent.activeConversationID)
        .task(id: agent.activeConversationID) {
            isFollowingLatestTurn = true
            scrollToLatest = true
        }
        .task(id: scrollToLatest) {
            guard scrollToLatest else { return }
            try? await Task.sleep(for: .milliseconds(50))
            if !Task.isCancelled { scrollToLatest = false }
        }
    }

    private func transcriptMessage(_ message: FlowcyChatMessage) -> ChatTranscriptListItem {
        let isUser = message.role == "user"
        let isLive = !isUser && agent.isStreaming && message.id == agent.messages.last?.id
        var blocks: [MessageBlock] = message.text.isEmpty ? [] : [
            .text(message.text, id: "\(message.id.uuidString)-text")
        ]
        blocks += (message.toolCalls ?? []).map(MessageBlock.toolCall)
        return .message(ChatMessage(id: message.id, role: isUser ? .user : .assistant, blocks: blocks, isStreaming: isLive))
    }

    private func argumentsMarkdown(_ value: JSONValue) -> String {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return "```json\n" + String(decoding: (try? encoder.encode(value)) ?? Data(), as: UTF8.self) + "\n```"
    }
}
