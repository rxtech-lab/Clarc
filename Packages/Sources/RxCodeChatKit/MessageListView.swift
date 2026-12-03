import SwiftUI
import Combine
import RxCodeCore

#if os(macOS)

extension EnvironmentValues {
    /// Host-provided actions shown at the trailing end of the transcript's last
    /// row once the response settles — the same spot as a message's copy button.
    @Entry public var chatTranscriptEndActions: AnyView? = nil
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
    /// Owns the debounced content-growth scroll.
    @State private var scrollTask: Task<Void, Never>?
    /// Owns the multi-frame "settle at the bottom" sweep used on session open
    /// and the streaming→settled handoff. Separate from `scrollTask` so a
    /// concurrent `scrollToBottomDebounced()` can't cancel it.
    @State private var settleScrollTask: Task<Void, Never>?
    /// Owns the fade-in. A separate handle so the content-growth path
    /// (`scrollToBottomDebounced`, which owns `scrollTask`) can't cancel the
    /// session-ready flip.
    @State private var readyTask: Task<Void, Never>?
    @State private var anchor = AutoScrollAnchor()
    @State private var isSessionReady = false
    /// Latest scroll phase — gates auto-scroll so it never fires while the user
    /// is driving the scroll.
    @State private var scrollPhase: ScrollPhase = .idle
    /// Re-asserts a freshly sent user message at the top while lazy layout,
    /// streaming rows, and the dynamic tail spacer settle.
    @State private var pinToTopTask: Task<Void, Never>?
    @State private var scrollViewHeight: CGFloat = 0
    @State private var latestUserMinY: CGFloat = 0
    @State private var tailSpacerMinY: CGFloat = 0
    @State private var activeTurnUserMessageID: UUID?
    @State private var isPinningLatestTurnToTop = false
    @State private var canReleasePinnedTurnByScroll = false
    @State private var pendingIndicatorSpacerReduction: CGFloat = 0
    @State private var activeTurnMaxMeasuredHeight: CGFloat = 0
    @State private var lastBottomScrollDate = Date.distantPast
    @State private var shouldScrollToBottom = false
    /// Whether the next `shouldScrollToBottom` request should animate. The
    /// stream-end re-assertion sets this false: the streaming→settled row handoff
    /// reflows the lazy list and snaps the offset, and an animated correction on
    /// top of that reads as a visible "scroll up, then glide to the end" jump.
    @State private var scrollToBottomAnimated = true
    @State private var isAtBottom = true
    @State private var scrollRequestTask: Task<Void, Never>?

    private static let bottomAnchorID = "message-list-bottom-anchor"
    private static let endOfScreenAnchorID = "message-list-end-of-screen"
    private static let userScrollDownDelta: CGFloat = 4
    private static let streamingIndicatorEstimatedHeight: CGFloat = 36
    private static let contentGrowthBottomScrollInterval: TimeInterval = 1
    private static let pinToTopAnimationDuration: Duration = .milliseconds(320)
    private static let pinToTopAnimationSeconds: Double = 0.32

    var body: some View {
        messageList
    }

    /// The rows inside the scroll content — extracted so the type-checker handles the
    /// content separately from the long modifier chain in `messageList`.
    @ViewBuilder
    private var messageListRows: some View {
        messageRows(settledItems[...])

        // Streaming view is outside VStack — text deltas don't affect settled layout
        if !windowState.focusMode {
            StreamingMessageView {
                rebuildSettledItems()
            }
            // Suppress layout animations when switching sessions so the pulse indicator
            // doesn't visually jump as StreamingMessageView changes height.
            .animation(.none, value: windowState.currentSessionId)
            .chatMessageListRowStyle()
        }

        if chatBridge.isStreaming && !chatBridge.hasPendingPlanDecision {
            // Hide the spinner/dots while the CLI is paused waiting on the
            // user's plan decision — the model isn't actually generating
            // tokens, so showing "in progress" is misleading.
            HStack(alignment: .top, spacing: 0) {
                StreamingIndicatorView(
                    isThinking: chatBridge.isThinking,
                    startDate: chatBridge.streamingStartDate,
                    agentProvider: chatBridge.agentProvider,
                    outputTokens: chatBridge.liveOutputTokens
                )
                Spacer(minLength: 40)
            }
            .chatMessageListRowStyle()
        }

        Color.clear
            .frame(height: 1)
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.frame(in: .named(chatContentCoordinateSpace)).minY
            } action: { newValue in
                updateTailSpacerMinY(newValue)
            }

        Color.clear
            .frame(height: 1)
            .id(Self.endOfScreenAnchorID)

        Color.clear
            .frame(height: minTailSpacer)

        Color.clear
            .frame(height: pinTailSpacerExtraHeight)

        bottomAnchor
    }

    /// A 1pt sentinel row at the end of the transcript — the target every
    /// scroll-to-bottom aims at.
    private var bottomAnchor: some View {
        Color.clear
            .frame(height: 1)
            .id(Self.bottomAnchorID)
    }

    private var messageList: some View {
        let base = ChatTranscriptList(
            items: transcriptItems,
            isStreaming: chatBridge.isStreaming,
            shouldScrollToBottom: shouldScrollToBottom,
            scrollToBottomAnimated: scrollToBottomAnimated,
            isAtBottom: $isAtBottom
        ) { accessory in
            transcriptAccessory(accessory)
        }
            // Mount the agent's message rows together, even when history
            // arrives after the loading indicator. The first message stays
            // stable when the CLI assigns the running session its final ID.
            .id(isAgentConversation ? chatBridge.messages.first?.id : nil)
            .opacity(isSessionReady || shouldShowEndLoadingIndicator ? 1 : 0)
        let scrolling = base
            .task(id: windowState.currentSessionId) {
                await handleSessionTask()
            }
        return scrolling
            .onChange(of: chatBridge.isLoadingFromDisk) { _, isLoading in
                handleLoadingChange(isLoading)
            }
            .onChange(of: chatBridge.isStreaming) { old, new in
                handleStreamingChange(old: old, new: new)
            }
            .onChange(of: chatBridge.sendRequestID) { _, _ in
                prepareForNewUserSend()
            }
            .onChange(of: chatBridge.interruptedSessionID) { rebuildSettledItems() }
            .onChange(of: windowState.focusMode) { rebuildSettledItems() }
            .onChange(of: isAgentConversation) { rebuildSettledItems() }
            .onChange(of: isAgentConversation ? chatBridge.messages.last(where: { $0.agentHasRead == true })?.id : nil) {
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
            .onChange(of: chatBridge.messages.last?.content) { _, _ in
                guard isSessionReady, !isAgentConversation else { return }
                requestScrollToBottomIfAtBottom()
            }
            .onChange(of: chatBridge.isStreaming ? nil : chatBridge.messages) { _, messages in
                if let messages, settled.source != messages { rebuildSettledItems() }
            }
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
        scrollTask?.cancel()
        scrollTask = nil
        settleScrollTask?.cancel()
        readyTask?.cancel()
        pinToTopTask?.cancel()
        cancelScrollRequest()
        activeTurnUserMessageID = nil
        isPinningLatestTurnToTop = false
        canReleasePinnedTurnByScroll = false
        pendingIndicatorSpacerReduction = 0
        activeTurnMaxMeasuredHeight = 0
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
        anchor.resetToBottom()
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
        anchor.resetToBottom()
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
        pendingIndicatorSpacerReduction = 0
        rebuildSettledItems()
        // The just-finished turn moves out of `StreamingMessageView` and into
        // the settled list. That row handoff makes the scroll content reload and can
        // momentarily snap the offset. Re-assert the bottom only if the user was
        // still following the bottom before the handoff.
        if wasAtBottom && !isAgentConversation {
            anchor.resetToBottom()
            // Non-animated: the row handoff above already reflowed the list and
            // snapped the offset. An animated correction on top of that reads as a
            // visible "scroll up, then glide back to the end" jump; snapping puts
            // the bottom back in the same beat as the reflow.
            requestScrollToBottomIfAtBottom(wasAtBottom, animated: false)
        }
    }

    // MARK: - Helpers

    @ViewBuilder
    private func messageRows(_ messages: some RandomAccessCollection<ChatMessage>) -> some View {
        ChatMessageListView(messages: Array(messages))
    }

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
            $0.content.hasPrefix(AgentMessageMarkup.tapbackPrefix) || $0.content.hasPrefix(AgentMessageMarkup.ownTapbackPrefix)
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
        scrollTask?.cancel()
        scrollTask = nil
        settleScrollTask?.cancel()
        pinToTopTask?.cancel()
        cancelScrollRequest()
        activeTurnUserMessageID = nil
        isPinningLatestTurnToTop = false
        canReleasePinnedTurnByScroll = false
        pendingIndicatorSpacerReduction = 0
        activeTurnMaxMeasuredHeight = 0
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

    // MARK: - Scrolling

    /// `true` while the user is driving the scroll — finger/trackpad down or a
    /// post-flick glide. Our own programmatic `.animating` scroll and the
    /// settled `.idle` state are not user-driven.
    private var isUserDrivenScroll: Bool {
        switch scrollPhase {
        case .interacting, .tracking, .decelerating: return true
        case .idle, .animating: return false
        @unknown default: return false
        }
    }

    /// A stricter check for releasing the mobile-style top pin. Desktop scroll
    /// animations can pass through `.decelerating`; treating that as a release
    /// makes the programmatic pin immediately bounce back to the bottom.
    private var isDirectUserScroll: Bool {
        switch scrollPhase {
        case .interacting, .tracking: return true
        case .idle, .animating, .decelerating: return false
        @unknown default: return false
        }
    }

    /// The user message whose geometry drives the active turn spacer.
    private var trackedUserMessageID: UUID? {
        activeTurnUserMessageID ?? settledItems.last(where: { $0.role == .user })?.id
    }

    private var minTailSpacer: CGFloat {
        16
    }

    /// Extra spacer for the active turn. It starts large enough for the sent
    /// user message to sit at the top, then shrinks as the assistant response
    /// grows into that space.
    private var pinTailSpacerExtraHeight: CGFloat {
        guard activeTurnUserMessageID != nil else { return 0 }
        guard scrollViewHeight > 0 else { return 0 }
        let latestTurnHeight = max(activeTurnMaxMeasuredHeight, rawActiveTurnMeasuredHeight)
        return max(0, scrollViewHeight - latestTurnHeight - minTailSpacer)
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        logScrollState("scrollToBottom.now")
        proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
    }

    /// Coalesced scroll-to-bottom for content growth. Streaming can update the
    /// geometry once per token; keep bottom-follow to at most one scroll per
    /// second so it doesn't fight SwiftUI's lazy layout.
    private func scrollToBottomDebounced(_ proxy: ScrollViewProxy) {
        guard scrollTask == nil else { return }
        logScrollState("scrollToBottom.debounceScheduled")
        let elapsed = Date().timeIntervalSince(lastBottomScrollDate)
        let delay = max(0, Self.contentGrowthBottomScrollInterval - elapsed)
        scrollTask = Task { @MainActor in
            let delayNanoseconds = UInt64(delay * 1_000_000_000)
            if delayNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: delayNanoseconds)
            }
            guard !Task.isCancelled else { return }
            scrollTask = nil
            guard !isUserDrivenScroll, !isPinningLatestTurnToTop else { return }
            lastBottomScrollDate = Date()
            logScrollState("scrollToBottom.debounceFired")
            scrollToBottom(proxy)
        }
    }

    /// Re-assert the bottom on every frame for a short window.
    ///
    /// A single scroll can land before the lazy stack has realized the freshly-rebuilt
    /// rows (session open / disk load), or while the streaming→settled row
    /// handoff is still reloading the list — in both cases the offset snaps to
    /// the top. Re-asserting corrects the snap within a frame, before it becomes
    /// visible. Bails the moment the user grabs the scroll so it never fights a
    /// drag — our own `.animating` scroll is not user-driven.
    private func settleAtBottom(proxy: ScrollViewProxy, reason: String) {
        settleScrollTask?.cancel()
        PerformanceDiagnostics.increment("chat.scroll_settle.\(reason)")
        settleScrollTask = Task { @MainActor in
            for _ in 0..<12 {
                guard !Task.isCancelled, !isUserDrivenScroll else { return }
                scrollToBottom(proxy)
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
    }

    /// Pin a freshly sent user message to the top of the viewport.
    private func pinSentMessageToTop(_ id: UUID, proxy: ScrollViewProxy, animated: Bool) {
        scrollTask?.cancel()
        scrollTask = nil
        settleScrollTask?.cancel()
        pinToTopTask?.cancel()
        canReleasePinnedTurnByScroll = false
        logScrollState("pinTop.scheduled")
        pinToTopTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(16))
            if animated {
                guard !Task.isCancelled else { return }
                logScrollState("pinTop.animated")
                withAnimation(.easeInOut(duration: Self.pinToTopAnimationSeconds)) {
                    proxy.scrollTo(id, anchor: .top)
                }
                try? await Task.sleep(for: Self.pinToTopAnimationDuration)
            }
            for attempt in 0..<8 {
                guard !Task.isCancelled else { return }
                if attempt == 0 || attempt == 7 {
                    logScrollState("pinTop.settle")
                }
                var transaction = Transaction()
                transaction.animation = nil
                withTransaction(transaction) {
                    proxy.scrollTo(id, anchor: .top)
                }
                try? await Task.sleep(for: .milliseconds(16))
            }
            guard !Task.isCancelled, isPinningLatestTurnToTop else { return }
            canReleasePinnedTurnByScroll = true
            logScrollState("pinTop.armedRelease")
        }
    }

    private func repinActiveTurnIfNeeded(proxy: ScrollViewProxy) -> Bool {
        guard isPinningLatestTurnToTop, let id = activeTurnUserMessageID else {
            return false
        }
        pinSentMessageToTop(id, proxy: proxy, animated: false)
        return true
    }

    private func releasePinnedTurnToBottom(proxy: ScrollViewProxy) {
        logScrollState("pinTop.releaseToBottom")
        pinToTopTask?.cancel()
        canReleasePinnedTurnByScroll = false
        isPinningLatestTurnToTop = false
        pendingIndicatorSpacerReduction = 0
        anchor.resetToBottom()
        scrollTask?.cancel()
        scrollTask = nil
        lastBottomScrollDate = Date()
        scrollToBottom(proxy)
    }

    /// `minY` of the latest user message — fed back from `ChatMessageListView`.
    private func updateLatestUserMinY(_ value: CGFloat) {
        guard abs(value - latestUserMinY) > 0.5 else { return }
        var transaction = Transaction()
        transaction.animation = nil
        withTransaction(transaction) { latestUserMinY = value }
        updateActiveTurnMaxMeasuredHeight()
        logScrollState("latestUserMinY.updated")
    }

    /// `minY` of the tail spacer — its distance from the user message is the
    /// height of the latest turn.
    private func updateTailSpacerMinY(_ value: CGFloat) {
        guard abs(value - tailSpacerMinY) > 0.5 else { return }
        let oldValue = tailSpacerMinY
        var transaction = Transaction()
        transaction.animation = nil
        withTransaction(transaction) {
            tailSpacerMinY = value
            if pendingIndicatorSpacerReduction > 0, value > oldValue {
                pendingIndicatorSpacerReduction = 0
            }
        }
        updateActiveTurnMaxMeasuredHeight()
        logScrollState("tailSpacerMinY.updated")
    }

    private var rawActiveTurnMeasuredHeight: CGFloat {
        max(0, tailSpacerMinY - latestUserMinY) + pendingIndicatorSpacerReduction
    }

    private func startActiveTurn(_ id: UUID) {
        activeTurnUserMessageID = id
        activeTurnMaxMeasuredHeight = 0
        updateActiveTurnMaxMeasuredHeight()
    }

    private func updateActiveTurnMaxMeasuredHeight() {
        guard activeTurnUserMessageID != nil else { return }
        let measured = rawActiveTurnMeasuredHeight
        guard measured > activeTurnMaxMeasuredHeight + 0.5 else { return }
        var transaction = Transaction()
        transaction.animation = nil
        withTransaction(transaction) {
            activeTurnMaxMeasuredHeight = measured
        }
    }

    private func logScrollState(_ label: String) {
        PerformanceDiagnostics.increment("chat.scroll_state.\(label)")
    }
}
#endif
