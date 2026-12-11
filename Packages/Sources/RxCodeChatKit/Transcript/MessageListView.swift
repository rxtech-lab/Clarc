import SwiftUI
import Combine
import RxCodeCore

#if os(macOS)

extension EnvironmentValues {
    /// Host-provided actions shown at the trailing end of the transcript's last
    /// row once the response settles — the same spot as a message's copy button.
    @Entry public var chatTranscriptEndActions: AnyView? = nil
    @Entry public var chatAgentPhotoRenderer: ((ChatMessage, AgentPhotoReference) -> AnyView)? = nil
}

nonisolated enum MessageListViewScrollPolicy {
    static func shouldRequestLiveBottomScroll(wasAtBottom: Bool) -> Bool {
        wasAtBottom
    }
}

/// Message scroll area — extracted from ChatView to isolate @Observable
/// dependencies on `messages`.
///
/// Behavior: freshly opened threads and new sends bring the latest turn into
/// view. Live assistant updates follow the bottom only while the user is still
/// at the bottom, so reading older messages is not interrupted by streaming
/// deltas or the streaming-to-settled handoff.
struct MessageListView: View {
    @Environment(\.isAgentConversation) private var isAgentConversation
    @Environment(ChatBridge.self) private var chatBridge
    @Environment(WindowState.self) private var windowState
    @Environment(\.chatTranscriptEndActions) private var transcriptEndActions
    @Environment(\.chatAgentPhotoRenderer) private var agentPhotoRenderer
    private struct SettledTranscript {
        let source: [ChatMessage]?
        let messages: [ChatMessage]
        let rows: [ChatTranscriptListItem]
        let agentConversation: Bool

        init(source: [ChatMessage]? = nil, messages: [ChatMessage] = [], agentConversation: Bool = false) {
            self.source = source
            self.messages = messages
            self.agentConversation = agentConversation
            rows = ChatTranscriptListItem.items(for: messages, agentConversation: agentConversation)
        }
    }

    @State private var settled = SettledTranscript()
    private var settledItems: [ChatMessage] { settled.messages }
    /// Owns the fade-in. A separate handle so the content-growth path
    /// (`scrollToBottomDebounced`, which owns `scrollTask`) can't cancel the
    /// session-ready flip.
    @State private var readyTask: Task<Void, Never>?
    @State private var isSessionReady = false
    @State private var shouldScrollToBottom = false
    /// Whether the next `shouldScrollToBottom` request should animate. The
    /// stream-end re-assertion sets this false: the streaming→settled row handoff
    /// reflows the lazy list and snaps the offset, and an animated correction on
    /// top of that reads as a visible "scroll up, then glide to the end" jump.
    @State private var scrollToBottomAnimated = true
    @State private var isAtBottom = true
    @State private var scrollRequestTask: Task<Void, Never>?

    var body: some View {
        messageList
    }

    private var messageList: some View {
        let base = ChatTranscriptList(
            items: transcriptItems,
            isStreaming: chatBridge.isStreaming,
            shouldScrollToBottom: shouldScrollToBottom,
            scrollToBottomAnimated: scrollToBottomAnimated,
            isAtBottom: $isAtBottom,
            agentPhoto: agentPhotoRenderer
        ) { accessory in
            transcriptAccessory(accessory)
        }
            // Mount the agent's message rows together, even when history
            // arrives after the loading indicator. The first message stays
            // stable when the CLI assigns the running session its final ID.
            .id(isAgentConversation ? chatBridge.messages.first?.id : nil)
            .opacity(isSessionReady || shouldShowEndLoadingIndicator ? 1 : 0)
        let session = base
            .task(id: windowState.currentSessionId) {
                await handleSessionTask()
            }
            .onChange(of: chatBridge.isLoadingFromDisk) { _, isLoading in
                handleLoadingChange(isLoading)
            }
            .onChange(of: chatBridge.isStreaming) { old, new in
                handleStreamingChange(old: old, new: new)
            }
            .onChange(of: chatBridge.sendRequestID) { _, _ in
                prepareForNewUserSend()
            }
        let lastReadMessageID = isAgentConversation
            ? chatBridge.messages.last(where: { $0.agentHasRead == true })?.id : nil
        let messageChanges = session
            .onChange(of: chatBridge.interruptedSessionID) { rebuildSettledItems() }
            .onChange(of: windowState.focusMode) { rebuildSettledItems() }
            .onChange(of: isAgentConversation) { rebuildSettledItems() }
            .onChange(of: lastReadMessageID) {
                rebuildSettledItems()
            }
            .onChange(of: chatBridge.messages.last?.id) { _, _ in
                handleLastMessageChange()
            }
            // Synthetic hook/auto-continue cards mutate the last message in
            // place (result: nil → result) without changing its id, content, or
            // the session-level isStreaming flag, so none of the other rebuild
            // triggers fire. They flip isResponseComplete when the result lands;
            // observe it so the running card refreshes to its result live
            // instead of only after a reload.
            .onChange(of: chatBridge.messages.last?.isResponseComplete) { _, _ in
                handleLastMessageChange()
            }
        let deletionCount: Int? = isAgentConversation && chatBridge.isStreaming
            ? chatBridge.messages.reduce(0) { $0 + ($1.deletedAgentBubbles?.count ?? 0) } : nil
        let scrollChanges = messageChanges
            .onChange(of: chatBridge.messages.last?.content) { _, _ in
                guard isSessionReady, !isAgentConversation else { return }
                requestScrollToBottomIfAtBottom()
            }
            .onChange(of: deletionCount) { _, deletionCount in
                if deletionCount != nil { rebuildSettledItems() }
            }
            .onChange(of: chatBridge.isStreaming ? nil : chatBridge.messages) { _, messages in
                if let messages, settled.source != messages { rebuildSettledItems() }
            }
        return scrollChanges
            .onChange(of: isSessionReady) { _, new in
                PerformanceDiagnostics.increment(new ? "chat.session_ready.true" : "chat.session_ready.false")
            }
            .onChange(of: settledItems.count) { _, new in
                PerformanceDiagnostics.record("chat.settled_items", value: Double(new))
            }
            .overlay {
                if settledItems.isEmpty && !chatBridge.isStreaming && windowState.currentSessionId == nil {
                    EmptySessionView()
                        .allowsHitTesting(false)
                }
            }
    }

    // MARK: - Session lifecycle

    private func handleSessionTask() async {
        PerformanceDiagnostics.increment("chat.session_task.fired")
        PerformanceDiagnostics.record("chat.bridge_messages", value: Double(chatBridge.messages.count))
        // When the CLI emits its first `system:init` event mid-stream, AppState
        // swaps currentSessionId from the local "pending-..." placeholder to
        // the real CLI sid. That id change re-fires this task even though the
        // user did not switch sessions — fading out here causes a visible blink.
        // Detect that case via chatBridge.isStreaming and keep the list visible.
        if chatBridge.isStreaming {
            rebuildSettledItems()
            if !isAgentConversation {
                requestScrollToBottomIfAtBottom()
            }
            if !isSessionReady { isSessionReady = true }
            PerformanceDiagnostics.increment("chat.session_task.streaming_path")
            return
        }
        isSessionReady = false
        readyTask?.cancel()
        cancelScrollRequest()
        rebuildSettledItems()
        if isAgentConversation {
            isSessionReady = !chatBridge.isLoadingFromDisk
            return
        }
        // Empty sessions appear instantly — unless we're still loading persisted
        // messages from disk, in which case `handleLoadingChange` fades the list
        // in once messages arrive, avoiding the empty → populated "blink".
        guard !settledItems.isEmpty else {
            if !chatBridge.isLoadingFromDisk {
                isSessionReady = true
            }
            return
        }
        // Re-assert the bottom across several frames: a single scroll can fire
        // before the lazy stack has realized the freshly-rebuilt rows, stranding the
        // view at the top — which the fade-in would then reveal.
        requestScrollToBottom()
        try? await Task.sleep(for: .milliseconds(48))  // let the first re-asserts land before fade-in
        withAnimation(.easeIn(duration: 0.15)) { isSessionReady = true }
    }

    private func handleLoadingChange(_ isLoading: Bool) {
        PerformanceDiagnostics.increment(isLoading ? "chat.disk_loading.started" : "chat.disk_loading.finished")
        // When a background disk load finishes for a freshly switched session,
        // rebuild the settled list and fade in — same sequence as the .task above.
        guard !isLoading else { return }
        rebuildSettledItems()
        if isAgentConversation {
            isSessionReady = true
            return
        }
        readyTask?.cancel()
        requestScrollToBottom()
        // Fade-in lives on `readyTask` so the content-growth path
        // (`scrollToBottomDebounced`, which owns `scrollTask`) cannot cancel it.
        readyTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(48))
            guard !Task.isCancelled, !isSessionReady else { return }
            withAnimation(.easeIn(duration: 0.15)) { isSessionReady = true }
        }
    }

    private func handleStreamingChange(old: Bool, new: Bool) {
        logScrollState("streamingChange")
        let wasAtBottom = isAtBottom
        // Only react when streaming ends — the settled list doesn't change at start.
        guard old && !new else {
            if !isAgentConversation { requestScrollToBottomIfAtBottom(wasAtBottom) }
            return
        }
        rebuildSettledItems()
        // The just-finished turn moves from the live rows into the settled list. That row handoff makes the scroll content reload and can
        // momentarily snap the offset. Re-assert the bottom only if the user was
        // still following the bottom before the handoff.
        if wasAtBottom && !isAgentConversation {
            // Non-animated: the row handoff above already reflowed the list and
            // snapped the offset. An animated correction on top of that reads as a
            // visible "scroll up, then glide back to the end" jump; snapping puts
            // the bottom back in the same beat as the reflow.
            requestScrollToBottomIfAtBottom(wasAtBottom, animated: false)
        }
    }

    // MARK: - Helpers

    private var transcriptItems: [ChatTranscriptListItem] {
        var items: [ChatTranscriptListItem] = [
            .accessory(.init(id: "desktop-top-padding", kind: .topPadding)),
        ]
        // The bridge stops streaming before onChange refreshes the settled
        // cache. Dropping the live rows in that frame clamps AppKit's scroll
        // position to the end of a temporarily shorter document.
        let messages = chatBridge.messages
        var displayed = settled
        if (messages.last?.isStreaming != true
            && (settled.source != messages || settled.agentConversation != isAgentConversation))
            || (isAgentConversation && settled.messages.first?.id != messages.first?.id) {
            displayed = SettledTranscript(
                source: messages,
                messages: settledOnlyMessages(from: messages),
                agentConversation: isAgentConversation
            )
        }
        let activeMessages = windowState.focusMode ? [] : activeResponseMessages(from: messages)
        if isAgentConversation && activeMessages.contains(where: {
            let text = $0.content
            return AgentMessageMarkup.startsAssistantTapback(text) || text.hasPrefix(AgentMessageMarkup.ownTapbackPrefix)
                || $0.toolCalls.contains { AgentMessagingTool.kind(of: $0) == .tapback }
        }) {
            // Live tapbacks can target any earlier user message.
            items += ChatTranscriptListItem.items(for: displayed.messages + activeMessages, agentConversation: true)
        } else {
            items += displayed.rows
            let transientMinSize = activeMessages.contains(where: \.isStreaming) ? 1 : 2
            items += ChatTranscriptListItem.items(for: activeMessages, transientGroupMinSize: transientMinSize, agentConversation: isAgentConversation)
            if isAgentConversation && !activeMessages.isEmpty {
                items = ChatTranscriptListItem.applyingAgentLayout(items)
            }
        }

        if shouldShowEndLoadingIndicator {
            items.append(.accessory(.init(id: "desktop-end-loading-indicator", kind: .loadingNext)))
        }

        if isAgentConversation {
            if !chatBridge.hasPendingPlanDecision,
               ChatTranscriptListItem.agentShowsTyping(messages: messages, isStreaming: chatBridge.isStreaming) {
                items.append(.accessory(.init(id: ChatTranscriptListItem.agentTypingAccessoryID, kind: .streamingIndicator)))
            }
            return items
        }

        if !chatBridge.isStreaming, !chatBridge.isLoadingFromDisk,
           displayed.messages.last?.role == .assistant, transcriptEndActions != nil {
            items.append(.accessory(.init(id: "desktop-end-actions", kind: .endActions)))
        }
        return items
    }

    private var shouldShowEndLoadingIndicator: Bool {
        (chatBridge.isLoadingFromDisk && chatBridge.messages.isEmpty)
            || (!isAgentConversation && chatBridge.isStreaming && !chatBridge.hasPendingPlanDecision)
    }

    @ViewBuilder
    private func transcriptAccessory(_ accessory: ChatTranscriptAccessory) -> some View {
        switch accessory.kind {
        case .topPadding:
            Color.clear.frame(height: 16)
        case .streamingIndicator where accessory.id == ChatTranscriptListItem.agentTypingAccessoryID:
            AgentTypingBubble()
        case .loadingNext, .streamingIndicator:
            HStack(alignment: .top, spacing: 0) {
                StreamingIndicatorView(
                    isThinking: chatBridge.isThinking,
                    startDate: chatBridge.streamingStartDate,
                    agentProvider: chatBridge.agentProvider,
                    outputTokens: chatBridge.liveOutputTokens
                )
                Spacer(minLength: 40)
            }
        case .endActions:
            HStack(alignment: .center, spacing: 8) {
                Spacer(minLength: 0)
                if let transcriptEndActions {
                    transcriptEndActions
                }
            }
            // Assistant bubbles reserve 40pt on the trailing edge; line the
            // actions up with their hover copy button.
            .padding(.trailing, 40)
        case .loadingPrevious, .outgoingText, .custom:
            EmptyView()
        }
    }

    // MARK: - Settled Items

    private func rebuildSettledItems() {
        PerformanceDiagnostics.increment("chat.settled_rebuild.total")
        let source = chatBridge.messages
        let settledSource = source.last?.isStreaming == true ? nil : source
        let messages = settledOnlyMessages(from: source)
        guard messages != settledItems || settled.source != settledSource || settled.agentConversation != isAgentConversation else {
            PerformanceDiagnostics.increment("chat.settled_rebuild.skipped_unchanged")
            return
        }
        var t = Transaction()
        t.animation = nil
        withTransaction(t) {
            settled = SettledTranscript(source: settledSource, messages: messages, agentConversation: isAgentConversation)
        }
        PerformanceDiagnostics.increment("chat.settled_rebuild.applied")
    }

    private func handleLastMessageChange() {
        guard isSessionReady, !chatBridge.isLoadingFromDisk else { return }
        let wasAtBottom = isAtBottom
        rebuildSettledItems()
        guard let last = chatBridge.messages.last else { return }
        logScrollState("lastMessageChange")
        if isAgentConversation {
            // Only an outgoing message can return the reader to the live edge.
            // While following, the native insertion already scrolls there.
            if last.role == .user, !wasAtBottom { requestScrollToBottom() }
        } else if last.role != .user {
            requestScrollToBottomIfAtBottom(wasAtBottom)
        }
    }

    private func prepareForNewUserSend() {
        logScrollState("prepareForNewUserSend")
        cancelScrollRequest()
    }

    private func requestScrollToBottom(animated: Bool = true, whileFollowing: Bool = false) {
        // Coalesce live updates. A session-open request always takes priority.
        let coalesced = whileFollowing && scrollRequestTask != nil && scrollToBottomAnimated == animated
        PerformanceDiagnostics.increment("chat.scroll_request.total")
        if coalesced { PerformanceDiagnostics.increment("chat.scroll_request.coalesced") }
        if chatBridge.isStreaming { PerformanceDiagnostics.increment("chat.scroll_request.streaming") }
        if animated { PerformanceDiagnostics.increment("chat.scroll_request.animated") }
        if coalesced { return }
        cancelScrollRequest()
        shouldScrollToBottom = false
        scrollToBottomAnimated = animated
        scrollRequestTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(10))
            guard !Task.isCancelled else { return }
            scrollRequestTask = nil
            guard !whileFollowing || isAtBottom else { return }
            shouldScrollToBottom = true
        }
    }

    /// Cancels any in-flight scroll request and clears the handle so the
    /// coalescing guard in `requestScrollToBottom` doesn't see a dead task as
    /// "still pending" and block future requests.
    private func cancelScrollRequest() {
        scrollRequestTask?.cancel()
        scrollRequestTask = nil
    }

    private func requestScrollToBottomIfAtBottom(_ atBottom: Bool? = nil, animated: Bool = true) {
        let shouldFollowBottom = atBottom ?? isAtBottom
        guard MessageListViewScrollPolicy.shouldRequestLiveBottomScroll(wasAtBottom: shouldFollowBottom) else {
            logScrollState("scrollToBottom.skippedNotAtBottom")
            return
        }
        requestScrollToBottom(animated: animated, whileFollowing: true)
    }

    /// Returns the last consecutive assistant sequence (including streaming turn) while streaming.
    /// Returns an empty array when not streaming so no separate streaming rows render.
    private func activeResponseMessages(from messages: [ChatMessage]) -> [ChatMessage] {
        guard messages.last?.isStreaming == true else { return [] }
        return chatSuppressPlanReadyFollowups(in: Array(messages[chatStreamingBoundaryIndex(in: messages)...]))
    }

    /// If streaming, returns only completed messages excluding the last consecutive (non-error) assistant sequence.
    /// If not streaming, returns all messages without the streaming flag.
    /// In focus mode, further filters to only user messages and completed assistant responses.
    private func settledOnlyMessages(from messages: [ChatMessage]) -> [ChatMessage] {
        var settled: [ChatMessage]
        if messages.last?.isStreaming == true {
            let boundary = chatStreamingBoundaryIndex(in: messages)
            settled = Array(messages[..<boundary]).filter { !$0.isStreaming }
        } else {
            settled = messages.filter { !$0.isStreaming }
        }
        if windowState.focusMode {
            let interruptedStart = chatBridge.interruptedSessionID == windowState.currentSessionId
                && chatBridge.interruptedSessionID != nil ? settled.lastIndex(where: { $0.role == .user }) : nil
            let filtered = settled[..<(interruptedStart ?? settled.endIndex)].filter {
                $0.role == .user || $0.isResponseComplete || $0.isCompactBoundary
            }
            settled = filtered + settled[(interruptedStart ?? settled.endIndex)...]
        }
        return chatSuppressPlanReadyFollowups(in: settled)
    }

    private func logScrollState(_ label: String) {
        PerformanceDiagnostics.increment("chat.scroll_state.\(label)")
    }
}
#endif
