import Combine
import OSLog
import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI
#if DEBUG
import QuartzCore
#endif

/// Read-write chat view. User messages are forwarded to the desktop and the
/// desktop agent's stream is mirrored back as `session_update` payloads.
struct MobileChatView: View {
    static let logger = Logger(
        subsystem: "com.idealapp.RxCodeMobile",
        category: "MobileChat"
    )

    @EnvironmentObject var state: MobileAppState
    @Environment(\.isAgentConversation) var isAgentConversation
    let sessionID: String
    /// Invoked after the thread is archived or deleted so the parent can pop
    /// this view — the thread is no longer reachable from the active list.
    var onClose: () -> Void = {}
    /// Off when a host owns the navigation bar, such as an agent's ongoing
    /// conversation in the Agent tab, where the title is the agent picker.
    var showsThreadToolbar = true
    var attachmentAgent: AgentHubAgent?
    /// Shared by the composer and the transcript, which shows an attachment
    /// as a pending bubble until the Mac's copy of the message arrives.
    @State private var attachmentDraft = MobileAgentAttachmentDraft()
    @State var isNearBottom: Bool = true
    @State var showingQueueSheet = false
    /// Set once the thread has been scrolled to its newest message on open.
    /// Until then, an arriving message jumps to the bottom without animation;
    /// after, message updates animate as the streaming follow.
    @State var didEstablishInitialScroll = false
    @State var showingRenameSheet = false
    @State var showingArchiveConfirm = false
    @State var showingDeleteConfirm = false
    @State var showingTodoSheet = false
    @State var showingRunProfiles = false
    @State var showingBrowser = false
    @State var showingChanges = false
    /// The question request whose sheet is currently presented, if any.
    @State var presentedQuestion: PendingQuestionPayload?
    /// The plan whose review sheet is currently presented, if any.
    @State var presentedPlan: PendingPlan?
    /// The pending desktop confirmation shown in the native alert.
    @State var presentedConfirmation: PendingConfirmationPayload?
    @State private var confirmationError: String?
    /// Local file link tapped in rendered markdown. Mobile fetches the content
    /// from the paired desktop before presenting it.
    @State var presentedFileLink: LocalFileLink?
    /// The message that sat at the top before an older page was requested. The
    /// viewport is restored to it after the page is prepended so the content
    /// the user was reading doesn't jump.
    @State var pendingTopAnchorID: UUID?
    /// Re-asserts the preserved position after SwiftUI has laid out a prepended
    /// page. A single `scrollTo` can fire before the lazy stack has realized the
    /// old anchor row.
    @State var loadMoreRestoreTask: Task<Void, Never>?
    /// Re-asserts the just-sent message pin while lazy row geometry, dynamic
    /// spacer height, and keyboard-driven composer movement settle.
    @State var pinToTopTask: Task<Void, Never>?
    /// Re-asserts the first scroll-to-bottom while the lazy stack and composer
    /// geometry settle on thread entry.
    @State var initialScrollTask: Task<Void, Never>?
    /// Owns coalesced automatic bottom-follow while streamed content grows.
    @State var autoBottomScrollTask: Task<Void, Never>?
    /// Prevents repeated scheduling while the delayed initial scroll is
    /// waiting for the first loaded page to finish laying out.
    @State var isEstablishingInitialScroll = false
    /// Hides the thread while the initial delayed scroll is pending, avoiding
    /// a visible flash at the top before the view lands on the latest message.
    @State var isInitialMessageListHidden = true
    /// Gates the scroll-up "load more" trigger until the initial scroll-to-
    /// bottom has settled, so opening a thread doesn't immediately page back.
    @State var didSettleInitialScroll = false
    /// True while the user is actively driving the scroll view (dragging or
    /// momentum). Layout- and keyboard-induced offset shifts happen outside
    /// these phases and must not be mistaken for a deliberate scroll-up.
    @State var isUserDragging = false
    /// While `false`, the stream no longer pulls the viewport to the bottom —
    /// set when the user scrolls up so they can read history without being
    /// yanked back down. Re-armed once they return to the bottom.
    @State var autoScrollEnabled = true
    /// Full height of the scroll view (independent of the keyboard).
    @State var scrollViewHeight: CGFloat = 0
    /// Global `minY` of the scroll view.
    @State var scrollViewMinY: CGFloat = 0
    /// Global `minY` of the floating composer stack — its top is the boundary
    /// between the visible chat area and the area covered by composer + keyboard.
    @State var composerMinY: CGFloat = 0
    /// `minY` of the latest user message in `chatContentCoordinateSpace`.
    @State var latestUserMinY: CGFloat = 0
    /// `minY` of the tail spacer in `chatContentCoordinateSpace`.
    @State var tailSpacerMinY: CGFloat = 0
    /// Set by `handleSend`; the next appended user message is the one we sent
    /// and should be pinned to the top of the viewport.
    @State var awaitingSentUserMessage = false
    /// User message for the active turn. Its trailing spacer persists even
    /// after manual scroll and shrinks as the assistant response fills in.
    @State var activeTurnUserMessageID: UUID?
    /// Immediate spacer reduction used while SwiftUI has not yet reported the
    /// streaming indicator's new tail geometry.
    @State var pendingIndicatorSpacerReduction: CGFloat = 0
    /// True only for the active send flow where the just-sent user message is
    /// actively kept at the top while layout and keyboard geometry settle.
    @State var isPinningLatestTurnToTop = false
    /// Prevents stale/user scroll phase callbacks from immediately canceling a
    /// new programmatic top-pin before it has settled.
    @State var canReleasePinnedTurnByScroll = false
    @State var distanceFromBottom: CGFloat = 0
    @State var lastAutoBottomScrollDate = Date.distantPast
    @State var packageShouldScrollToBottom = false
    @State var packageScrollRequestTask: Task<Void, Never>?
    @State var packageScrollAnimated = false
    @State var minimumThreadLoadElapsed = false
    @State var isThreadLoadingOverlayVisible = true
    @State var threadLoadingHideTask: Task<Void, Never>?
    /// The agent message the next send replies to (agent conversations only).
    @State var agentReplyQuote: String?
    @State var tapbackError: String?

    private static let bottomAnchorID = "message-list-bottom"
    private static let endOfScreenAnchorID = "message-list-end-of-screen"
    /// Distance from the bottom past which the "scroll to bottom" button shows.
    private static let nearBottomThreshold: CGFloat = 120
    /// Distance from the true bottom within which auto-follow re-arms. Kept
    /// small on purpose: the bottom is always reachable regardless of thread
    /// length, so this works even for threads barely taller than the viewport.
    private static let atBottomThreshold: CGFloat = 16
    /// Minimum upward scroll delta (points) that counts as the user
    /// deliberately leaving the bottom.
    private static let userScrollUpDelta: CGFloat = 4
    /// Load older messages once the viewport scrolls within this many points
    /// of the top.
    private static let loadMoreThreshold: CGFloat = 150
    /// Approximate indicator height plus LazyVStack spacing. Cleared once the
    /// tail marker reports the indicator in measured geometry.
    private static let streamingIndicatorEstimatedHeight: CGFloat = 36
    /// Maximum automatic bottom-follow cadence while content streams in.
    private static let autoBottomScrollInterval: TimeInterval = 2
    private static let pinToTopAnimationDuration: Duration = .milliseconds(320)
    private static let pinToTopAnimationSeconds: Double = 0.32

    var body: some View {
        if state.sessionSummary(sessionID: sessionID)?.threadLabel == ChatSession.codingPlanLabel {
            MobileDebateView(sessionID: resolvedSessionID)
                .id("\(state.pairedDesktopPubkey)/\(resolvedSessionID)")
        } else {
            regularChat
        }
    }

    private var regularChat: some View {
        activeThreadLayout
            .animation(.easeInOut(duration: 0.25), value: shouldShowThreadLoading)
            .onDisappear {
                packageScrollRequestTask?.cancel()
                packageScrollRequestTask = nil
            }
            .navigationBarTitleDisplayMode(.inline)
            .navigationTitle(showsThreadToolbar ? title : "")
            .toolbar {
                if showsThreadToolbar { threadActionsToolbar }
                if let desktop = state.activePairedDesktop, desktop.voiceCalls?.supports(.phone) == true,
                   let session = state.sessions.first(where: { $0.id == resolvedSessionID && !$0.isArchived }),
                   let provider = session.voiceProvider {
                    ToolbarItem(placement: .topBarTrailing) {
                        MobileVoiceCallButton(target: .init(conversation: .thread(projectID: session.projectId, sessionID: session.id,
                                                                                  provider: provider, workspaceID: session.voiceWorkspaceID),
                                                            title: session.title, agentProfileID: session.agentProfileID), desktop: desktop)
                    }
                }
            }
            .task(id: sessionID) {
                AnalyticsService.shared.log(.threadOpened, parameters: [
                    "session_id": sessionID,
                ])
                await runThreadLoadingGate()
            }
            .task(id: resolvedSessionID) {
                if !MobileDraftSessionID.isDraft(resolvedSessionID) {
                    await state.subscribe(to: resolvedSessionID, cacheAgentHistory: isAgentConversation)
                    if !isAgentConversation { await refreshDiffBanner() }
                }
            }
            .onChange(of: isThreadLoadingMessages) { _, isLoading in
                handleThreadLoadingChange(isLoading)
            }
            .onChange(of: isStreaming) { _, streaming in
                // A finished turn may have edited files — refresh the diff
                // banner so it reflects the latest thread changes.
                guard !isAgentConversation, !streaming else { return }
                Task { await refreshDiffBanner() }
            }
            .sheet(isPresented: $showingQueueSheet) {
                QueuedMessagesSheet(
                    messages: queuedMessages,
                    sendMode: state.sessions.first { $0.id == resolvedSessionID }?.queuedSendMode
                        ?? (isStreaming ? .steer : .wait),
                    onRemove: removeQueued,
                    onAction: { message, text, interrupt in
                        try await state.queueMessageAction(sessionID: sessionID, queuedID: message.id, text: text, interrupt: interrupt)
                    }
                )
            }
            .sheet(isPresented: $showingRenameSheet) {
                RenameThreadSheet(currentTitle: title) { newTitle in
                    Task { await state.renameThread(sessionID: sessionID, title: newTitle) }
                }
            }
            .sheet(isPresented: $showingTodoSheet) {
                ThreadTodoSheet(
                    threadTitle: title,
                    todos: todos ?? [],
                    summary: threadSummary
                )
            }
            .sheet(isPresented: $showingRunProfiles) {
                if let projectID = currentProjectID {
                    NavigationStack {
                        MobileRunProfilesView(projectID: projectID)
                            .environmentObject(state)
                            .task {
                                await state.refreshFromDesktop(reason: "open_run_profiles")
                            }
                    }
                    .mobileSheetPresentation()
                }
            }
            .sheet(isPresented: $showingChanges) {
                ThreadChangesSheet(sessionID: sessionID)
                    .environmentObject(state)
                    .mobileSheetPresentation([.large])
            }
            .sheet(item: $presentedFileLink) { link in
                MobileRemoteFilePreviewSheet(link: link)
                    .environmentObject(state)
                    .mobileSheetPresentation([.large])
            }
            .fullScreenCover(isPresented: $showingBrowser) {
                NavigationStack {
                    MobileInAppBrowserView(
                        initialURL: browserLaunchURL,
                        proxyInfo: state.desktopWebProxy
                    )
                }
            }
            .sheet(item: $presentedQuestion) { question in
                MobileQuestionSheet(
                    request: question,
                    remainingCount: max(0, sessionQuestions.count - 1),
                    onSubmit: { answers in
                        Task { await state.answerQuestion(toolUseID: question.toolUseID, answers: answers) }
                    },
                    onSkipAll: {
                        Task { await state.skipQuestion(toolUseID: question.toolUseID) }
                    }
                )
            }
            .onChange(of: sessionQuestions) { _, questions in
                // A question resolved elsewhere (desktop or another device)
                // should close a now-stale sheet.
                if let presented = presentedQuestion,
                   !questions.contains(where: { $0.toolUseID == presented.toolUseID })
                {
                    presentedQuestion = nil
                }
            }
            .alert(
                presentedConfirmation?.title ?? "",
                isPresented: Binding(
                    get: { presentedConfirmation != nil },
                    set: { if !$0 { presentedConfirmation = nil } }
                ),
                presenting: presentedConfirmation
            ) { confirmation in
                Button(confirmation.confirmLabel, role: confirmation.isDestructive ? .destructive : nil) {
                    respondToConfirmation(confirmation, confirmed: true)
                }
                Button(confirmation.cancelLabel, role: .cancel) {
                    respondToConfirmation(confirmation, confirmed: false)
                }
            } message: { confirmation in
                if let message = confirmation.message {
                    Text(message)
                }
            }
            .mobileStatusToast($confirmationError)
            .mobileStatusToast($tapbackError)
            .onChange(of: sessionConfirmations) { old, confirmations in
                // A prompt settled elsewhere (desktop or another device) closes
                // the now-stale alert; a newly queued one opens right away.
                if let presented = presentedConfirmation,
                   !confirmations.contains(where: { $0.id == presented.id })
                {
                    presentedConfirmation = nil
                }
                let known = Set(old.map(\.id))
                if presentedConfirmation == nil,
                   let arrived = confirmations.first(where: { !known.contains($0.id) })
                {
                    presentedConfirmation = arrived
                }
            }
            .onAppear {
                if presentedConfirmation == nil {
                    presentedConfirmation = sessionConfirmations.first
                }
            }
            .sheet(item: $presentedPlan) { plan in
                PlanSheetView(
                    plan: plan,
                    remainingCount: max(0, pendingPlans.count - 1),
                    onSubmit: { toolCallID, action in
                        Task {
                            await state.respondToPlanDecision(
                                toolUseID: toolCallID,
                                sessionID: sessionID,
                                action: action
                            )
                        }
                        presentedPlan = nil
                    },
                    onClose: { presentedPlan = nil }
                )
                .mobileSheetPresentation([.large])
            }
            .onChange(of: sessionPlans) { _, plans in
                // The plan resolved (decided here or on another device) or
                // vanished — close the now-stale sheet.
                guard let presented = presentedPlan else { return }
                let stillPending = plans.contains {
                    $0.toolCallId == presented.toolCallId && !$0.isDecided
                }
                if !stillPending { presentedPlan = nil }
            }
            .confirmationDialog(
                "Archive this thread?",
                isPresented: $showingArchiveConfirm,
                titleVisibility: .visible
            ) {
                Button("Archive", role: .destructive) { performArchive() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Archived threads are hidden from the list. You can still find them on your Mac.")
            }
            .confirmationDialog(
                "Delete this thread?",
                isPresented: $showingDeleteConfirm,
                titleVisibility: .visible
            ) {
                Button("Delete", role: .destructive) { performDelete() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This permanently deletes the thread and all of its messages. This cannot be undone.")
            }
    }

    // MARK: - Active Thread Layout

    private var activeThreadLayout: some View {
        ZStack(alignment: .bottom) {
            MobileChatTranscript(
                state: state,
                snapshot: MobileChatTranscriptSnapshot(
                    peer: state.pairedDesktopPubkey,
                    agentConversation: isAgentConversation,
                    sessionID: resolvedSessionID,
                    items: mobileTranscriptItems,
                    isStreaming: isStreaming,
                    isThinking: isThinking,
                    shouldScrollToBottom: packageShouldScrollToBottom,
                    scrollToBottomAnimated: packageScrollAnimated,
                    hasMorePrevious: didSettleInitialScroll
                        && state.hasMoreMessages(sessionID: sessionID)
                        && !state.isLoadingMoreMessages(sessionID: sessionID),
                    tailSpacer: minTailSpacer
                ),
                isAtBottom: $isNearBottom,
                loadMorePrevious: loadMorePreviousMessages,
                pendingAttachment: attachmentAgent == nil ? nil : attachmentDraft
            )
            .equatable()
            .background {
                #if DEBUG
                MobileChatFrameMonitor(messageCount: messages.count, isStreaming: isStreaming)
                    .allowsHitTesting(false)
                #endif
            }
            .opacity(!isAgentConversation && isInitialMessageListHidden && !messages.isEmpty ? 0 : 1)
            .animation(.easeInOut(duration: 0.18), value: isInitialMessageListHidden)
            .mobileDismissesKeyboardOnScroll(.interactively)
            .onGeometryChange(for: CGRect.self) { proxy in
                proxy.frame(in: .global)
            } action: { rect in
                if abs(rect.height - scrollViewHeight) > 0.5 { scrollViewHeight = rect.height }
                if abs(rect.minY - scrollViewMinY) > 0.5 { scrollViewMinY = rect.minY }
            }
            .onAppear {
                establishInitialPackageScroll(reason: "onAppear")
            }
            .task {
                try? await Task.sleep(for: .seconds(0.8))
                guard !Task.isCancelled else { return }
                didSettleInitialScroll = true
            }
            .onChange(of: isNearBottom) { _, nearBottom in
                if nearBottom {
                    autoScrollEnabled = true
                    isPinningLatestTurnToTop = false
                } else if didEstablishInitialScroll {
                    autoScrollEnabled = false
                }
            }
            .onChange(of: messages.last?.id) { _, _ in
                guard let last = messages.last else { return }
                if last.role == .user, awaitingSentUserMessage, isAgentConversation {
                    // Agent conversations read like a messaging app: the sent
                    // message lands at the bottom instead of pinning to the top.
                    awaitingSentUserMessage = false
                    autoScrollEnabled = true
                    didEstablishInitialScroll = true
                    isInitialMessageListHidden = false
                    requestPackageScrollToBottom(reason: "send")
                    return
                }
                if last.role == .user, awaitingSentUserMessage {
                    awaitingSentUserMessage = false
                    autoScrollEnabled = false
                    activeTurnUserMessageID = last.id
                    isPinningLatestTurnToTop = true
                    didEstablishInitialScroll = true
                    isInitialMessageListHidden = false
                    return
                }
                if !didEstablishInitialScroll {
                    establishInitialPackageScroll(reason: "messagesArrived")
                }
                // MessageList owns content following and preserves the user's
                // anchor; a second request here restarts its scroll animation.
            }
            .onChange(of: attachmentDraft.pending?.id) { _, id in
                if id != nil { requestPackageScrollToBottom(reason: "send") }
            }
            .onChange(of: syncedPendingAttachmentID) { _, id in
                if let id { attachmentDraft.clearPending(id: id) }
            }
            .onChange(of: isStreaming) { _, streaming in
                if !streaming {
                    pendingIndicatorSpacerReduction = 0
                    isPinningLatestTurnToTop = false
                }
            }
            .onChange(of: composerMinY) { oldValue, newValue in
                guard didEstablishInitialScroll, abs(newValue - oldValue) > 0.5, autoScrollEnabled else { return }
                requestPackageScrollToBottom(reason: "composer")
            }
            .overlay(alignment: .bottomLeading) {
                ZStack {
                    if !isNearBottom {
                        scrollToBottomButton()
                            .padding(.leading, 16)
                            .padding(.bottom, scrollToBottomButtonBottomPadding)
                            .transition(.scale.combined(with: .opacity))
                            .zIndex(1)
                            .onAppear {
                                Self.logger.debug(
                                    "[ScrollButton] appeared bottomPadding=\(Double(scrollToBottomButtonBottomPadding), privacy: .public)"
                                )
                            }
                            .onDisappear {
                                Self.logger.debug("[ScrollButton] disappeared")
                            }
                    }
                }
                .animation(.spring(duration: 0.25), value: isNearBottom)
            }

            VStack(spacing: 0) {
                if !isAgentConversation, !queuedMessages.isEmpty {
                    queuedPreviewPill
                        .padding(.horizontal, 12)
                        .padding(.bottom, 4)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                if !sessionConfirmations.isEmpty {
                    confirmationBanner
                        .padding(.horizontal, 12)
                        .padding(.bottom, 4)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                if !sessionQuestions.isEmpty {
                    questionQueueBanner
                        .padding(.horizontal, 12)
                        .padding(.bottom, 4)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                if !pendingPlans.isEmpty {
                    planBanner
                        .padding(.horizontal, 12)
                        .padding(.bottom, 4)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                if !isAgentConversation, shouldShowDiffBanner {
                    diffBanner
                        .padding(.horizontal, 12)
                        .padding(.bottom, 4)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                MobileChatComposer(
                    attachment: attachmentDraft,
                    attachmentAgent: attachmentAgent,
                    replyQuote: $agentReplyQuote,
                    isStreaming: !isAgentConversation && isStreaming,
                    onSend: handleSend,
                    onStop: handleStop,
                    onResume: !isAgentConversation && state.sessionSummary(sessionID: sessionID)?.isInterrupted == true ? {
                        Task { await state.sendUserMessage("Resume", sessionID: sessionID, resumeInterruptedTurn: true) }
                    } : nil
                )
            }
            .animation(.easeInOut(duration: 0.2), value: queuedMessages.count)
            .animation(.easeInOut(duration: 0.2), value: sessionQuestions.count)
            .animation(.easeInOut(duration: 0.2), value: sessionConfirmations.count)
            .animation(.easeInOut(duration: 0.2), value: pendingPlans.count)
            .animation(.easeInOut(duration: 0.2), value: shouldShowDiffBanner)
            .background(Color.clear)
            .zIndex(2)
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.frame(in: .global).minY
            } action: { newValue in
                // Sub-point jitter while the keyboard animates or the field
                // grows would otherwise re-render the whole thread every frame.
                guard abs(newValue - composerMinY) > 0.5 else { return }
                composerMinY = newValue
            }

            if shouldShowThreadLoading {
                MobileThreadLoadingOverlay()
                    .transition(
                        .asymmetric(
                            insertion: .opacity.combined(with: .scale(scale: 0.98)),
                            removal: .opacity.combined(with: .move(edge: .bottom))
                        )
                    )
                    .zIndex(3)
            } else if !MobileDraftSessionID.isDraft(sessionID), state.messagesBySession[resolvedSessionID] == nil {
                ContentUnavailableView {
                    Label("Unable to Load Conversation", systemImage: "exclamationmark.triangle")
                } description: {
                    Text("Your Mac didn’t return the messages for this conversation.")
                } actions: {
                    Button("Retry") {
                        MobileHaptics.buttonTap()
                        Task { await state.subscribe(to: resolvedSessionID, cacheAgentHistory: isAgentConversation) }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.background)
                .zIndex(3)
            }
        }
        .environment(\.agentConversationActions, isAgentConversation ? agentConversationActions : nil)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-screen")
        .environment(\.openURL, OpenURLAction { url in
            if let link = LocalFileLink.parse(url) {
                presentedFileLink = link
                return .handled
            }
            return .systemAction
        })
    }

    private var syncedPendingAttachmentID: UUID? {
        guard let pending = attachmentDraft.pending,
              messages.contains(where: { $0.id == pending.id }) else { return nil }
        return pending.id
    }

    private var mobileTranscriptItems: [ChatTranscriptListItem] {
        #if DEBUG
        let preparationStart = CACurrentMediaTime()
        #endif
        let currentMessages = messages
        var items: [ChatTranscriptListItem] = [
            .accessory(.init(id: "mobile-top-padding", kind: .topPadding)),
        ]
        if isLoadingMore {
            items.append(.accessory(.init(id: "mobile-loading-previous", kind: .loadingPrevious)))
        }
        items += ChatTranscriptListItem.items(for: currentMessages, agentConversation: isAgentConversation)
        if shouldShowEndLoadingIndicator {
            items.append(.accessory(.init(id: "mobile-end-loading-indicator", kind: .loadingNext)))
        } else if isAgentConversation, ChatTranscriptListItem.agentShowsTyping(messages: currentMessages, isStreaming: isStreaming) {
            items.append(.accessory(.init(id: ChatTranscriptListItem.agentTypingAccessoryID, kind: .streamingIndicator)))
        }
        if attachmentAgent != nil, attachmentDraft.pending != nil, syncedPendingAttachmentID == nil {
            items.append(.accessory(.init(id: MobileChatTranscript.pendingAttachmentAccessoryID, kind: .custom)))
        }
        items.append(.accessory(.init(id: "mobile-bottom-spacer", kind: .custom)))
        #if DEBUG
        MobileChatPerformanceDiagnostics.record("transcript_build", since: preparationStart,
                                                messages: currentMessages.count, rows: items.count)
        #endif
        return items
    }

    private var shouldShowEndLoadingIndicator: Bool {
        (!isAgentConversation && isStreaming) || (isThreadLoadingMessages && messages.isEmpty)
    }

    var messages: [ChatMessage] {
        state.messages(sessionID: sessionID)
    }

    var currentProjectID: UUID? {
        state.sessionSummary(sessionID: sessionID)?.projectId
    }

    private var browserLaunchURL: URL? {
        let threadURL = MobileBrowserURLDetector.detect(in: messages.map(\.content))
        if let threadURL { return threadURL }
        guard let projectID = currentProjectID else { return nil }
        let taskText = state.runTasks(for: projectID).flatMap { task in
            [task.commandPreview, task.terminalOutputTail ?? ""]
        }
        return MobileBrowserURLDetector.detect(in: taskText)
    }

    var title: String {
        state.sessionSummary(sessionID: sessionID)?.title ?? String(localized: "Thread")
    }

    /// Live todos from synced messages when available, otherwise from the
    /// desktop session summary. Codex plan updates arrive as desktop-owned
    /// snapshots rather than `TodoWrite` message tool calls.
    var todos: [TodoItem]? {
        TodoExtractor.latest(in: messages)
            ?? state.sessionSummary(sessionID: sessionID)?.todos
    }

    /// The desktop-generated summary for this thread, if one exists. Summaries
    /// are produced once a thread finishes a turn, so live threads may not have
    /// one yet.
    private var threadSummary: MobileThreadSummary? {
        state.threadSummary(sessionID: sessionID)
    }

    private var resolvedSessionID: String {
        state.resolveSessionID(sessionID)
    }

    private var isStreaming: Bool {
        state.isSessionStreaming(sessionID)
    }

    private var isThinking: Bool {
        state.isSessionThinking(sessionID)
    }

    private var isLoadingMore: Bool {
        state.isLoadingMoreMessages(sessionID: sessionID)
    }

    var isThreadLoadingMessages: Bool {
        state.isLoadingThreadMessages(sessionID: sessionID)
    }

    private var shouldShowThreadLoading: Bool {
        !MobileDraftSessionID.isDraft(sessionID)
            && messages.isEmpty
            && isThreadLoadingOverlayVisible
    }

    var queuedMessages: [QueuedUserMessage] {
        state.queuedMessages(sessionID: sessionID)
    }

    /// `AskUserQuestion` calls awaiting an answer for this thread.
    var sessionQuestions: [PendingQuestionPayload] {
        state.pendingQuestions(sessionID: sessionID)
    }

    /// Desktop prompts awaiting a decision for this thread.
    var sessionConfirmations: [PendingConfirmationPayload] {
        state.pendingConfirmations(sessionID: sessionID)
    }

    func respondToConfirmation(_ confirmation: PendingConfirmationPayload, confirmed: Bool) {
        if confirmed && confirmation.isDestructive {
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
        } else {
            MobileHaptics.buttonTap()
        }
        presentedConfirmation = nil
        Task {
            do {
                try await state.respondToConfirmation(id: confirmation.id, confirmed: confirmed)
            } catch {
                MobileHaptics.connectionError()
                confirmationError = String(localized: "Couldn’t send your decision to your Mac. Tap Review to retry.")
            }
        }
    }

    /// Every plan card for this thread (pending + decided), derived from the
    /// synced messages via the shared `PlanLogic`.
    var sessionPlans: [PendingPlan] {
        state.pendingPlans(sessionID: sessionID)
    }

    /// Plans still awaiting a decision — what the plan banner surfaces.
    var pendingPlans: [PendingPlan] {
        sessionPlans.filter { !$0.isDecided && !$0.isStreaming }
    }

    /// Files edited across this thread, from the latest change overview the
    /// desktop sent — only when that overview belongs to this thread.
    var diffBannerEdits: [SyncFileEdit] {
        guard let changes = state.threadChanges,
              changes.sessionID == resolvedSessionID || changes.sessionID == sessionID
        else { return [] }
        return changes.turnEdits
    }

    /// The diff banner stays hidden mid-turn so it doesn't flicker as edits
    /// land; it reappears once the turn finishes and the overview refreshes.
    var shouldShowDiffBanner: Bool {
        !isStreaming && !diffBannerEdits.isEmpty
    }

    private func refreshDiffBanner() async {
        guard !MobileDraftSessionID.isDraft(resolvedSessionID) else { return }
        await state.requestThreadChanges(sessionID: resolvedSessionID)
    }

    // MARK: - Replies and tapbacks

    /// Swipe or menu Reply quotes a bubble above the composer; a tapback is
    /// sent to the agent right away.
    private var agentConversationActions: AgentConversationActions {
        AgentConversationActions(
            reply: { text in
                MobileHaptics.buttonTap()
                withAnimation(.snappy(duration: 0.2)) { agentReplyQuote = AgentMessageMarkup.quote(text) }
            },
            react: { tapback, text, ownMessageID in
                MobileHaptics.buttonTap()
                let message = AgentMessageMarkup.tapback(tapback, on: text, ownMessageID: ownMessageID)
                Task {
                    if !(await state.sendUserMessage(message, sessionID: sessionID)) {
                        MobileHaptics.connectionError()
                        tapbackError = String(localized: "Your reaction didn’t reach your Mac. Reconnect and try again.")
                    }
                }
            }
        )
    }

    // MARK: - Scroll to bottom button

    private func scrollToBottomButton() -> some View {
        Button {
            Self.logger.info(
                "[ScrollButton] tap session=\(sessionID, privacy: .public) messages=\(messages.count, privacy: .public) distance=\(Double(distanceFromBottom), privacy: .public) padding=\(Double(scrollToBottomButtonBottomPadding), privacy: .public)"
            )
            autoScrollEnabled = true
            isUserDragging = false
            autoBottomScrollTask?.cancel()
            autoBottomScrollTask = nil
            isPinningLatestTurnToTop = false
            requestPackageScrollToBottom(reason: "button")
        } label: {
            Image(systemName: "arrow.down")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: 36, height: 36)
                .background(
                    Circle()
                        .fill(.regularMaterial)
                )
                .overlay(
                    Circle()
                        .stroke(Color.secondary.opacity(0.2), lineWidth: 0.5)
                )
                .shadow(color: .black.opacity(0.12), radius: 6, x: 0, y: 2)
        }
        .frame(width: 48, height: 48)
        .contentShape(Circle())
        .buttonStyle(.plain)
        .accessibilityLabel("Scroll to bottom")
    }

}

/// Keep draft edits local so typing does not rebuild the transcript or refresh
/// its collection view cells. MobileInputBar clears the draft before sending.
private struct MobileChatComposer: View {
    @Environment(\.isAgentConversation) private var isAgentConversation
    @EnvironmentObject private var state: MobileAppState
    let attachment: MobileAgentAttachmentDraft
    let attachmentAgent: AgentHubAgent?
    @Binding var replyQuote: String?
    let isStreaming: Bool
    let onSend: (String) async -> Bool
    let onStop: () -> Void
    let onResume: (() -> Void)?
    @State private var text = ""
    @State private var deliveryFailed = false

    var body: some View {
        VStack(spacing: 6) {
            if isAgentConversation, let quote = replyQuote {
                AgentReplyComposerPreview(quote: quote) {
                    MobileHaptics.buttonTap()
                    withAnimation(.snappy(duration: 0.2)) { replyQuote = nil }
                }
                .padding(.horizontal, 16)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            MobileInputBar(text: $text, isStreaming: isStreaming, onSend: { message in
                let quote = isAgentConversation ? replyQuote : nil
                if !attachment.files.isEmpty, let agent = attachmentAgent {
                    // The message moves into the transcript as a pending bubble,
                    // which reports progress and offers a retry if it fails.
                    if quote != nil { withAnimation(.snappy(duration: 0.2)) { replyQuote = nil } }
                    let caption = quote.map { AgentMessageMarkup.reply(to: $0, text: message) } ?? message
                    Task { _ = try? await attachment.send(caption: caption, to: agent, in: state) }
                    return
                }
                if quote != nil { withAnimation(.snappy(duration: 0.2)) { replyQuote = nil } }
                Task {
                    if !(await onSend(quote.map { AgentMessageMarkup.reply(to: $0, text: message) } ?? message)), isAgentConversation {
                        text = text.isEmpty ? message : message + "\n" + text
                        replyQuote = quote
                        deliveryFailed = true
                        MobileHaptics.connectionError()
                    }
                }
            }, onStop: onStop, onResume: onResume, canSendWithoutText: attachment.hasAttachments, attachmentDraft: attachmentAgent == nil ? nil : attachment)
        }
        .mobileAttachmentFeedback(attachment)
        .animation(.snappy(duration: 0.2), value: replyQuote)
        .alert("Could Not Send Message", isPresented: $deliveryFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Your draft is saved in the composer. Reconnect to your Mac to send it.")
        }
    }
}
