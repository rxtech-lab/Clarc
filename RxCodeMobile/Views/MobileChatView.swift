import Combine
import OSLog
import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI

/// Read-write chat view. User messages are forwarded to the desktop and the
/// desktop agent's stream is mirrored back as `session_update` payloads.
struct MobileChatView: View {
    static let logger = Logger(
        subsystem: "com.idealapp.RxCodeMobile",
        category: "MobileChat"
    )

    @EnvironmentObject var state: MobileAppState
    @Environment(\.isAgentConversation) var isAgentConversation
    @Environment(\.mobileAgentTabActivity) private var agentTabActivity
    @Environment(\.scenePhase) private var scenePhase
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
    /// Native detail sheet opened from a `show_ui` card (`view_project` / `view_thread`).
    @State var presentedCardDetail: MobileCardDetailTarget?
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
    @State private var viewportScrollTask: Task<Void, Never>?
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

    private var activeAgentRelayTarget: MobileAgentRelayTarget? {
        MobileAgentRelayTarget(
            session: resolvedSessionID, peer: state.pairedDesktopPubkey, account: agentTabActivity?.account,
            producerAccountTag: state.agentHub.agentRelayAccountTag, relayURL: state.relayURL,
            isVisibleAgentChat: isAgentConversation && attachmentAgent != nil && agentTabActivity?.isVisible == true,
            supportsRelay: state.isPaired && state.agentHub.supportsAgentRelay == true && state.client.supportsAgentMessageRelay
        )
    }

    private var legacySubscriptionSession: String? {
        guard !MobileDraftSessionID.isDraft(resolvedSessionID), activeAgentRelayTarget == nil else { return nil }
        if isAgentConversation, attachmentAgent != nil, agentTabActivity?.isVisible == false { return nil }
        return resolvedSessionID
    }

    private var regularChat: some View {
        activeThreadLayout
            .task(id: visibleAssistantReply) {
                guard let reply = visibleAssistantReply else { return }
                // Coalesce text deltas before reporting the version on screen.
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled else { return }
                await state.reportAssistantRepliesRead(reply.receipts, to: reply.peer)
            }
            .animation(.easeInOut(duration: 0.25), value: shouldShowThreadLoading)
            .onDisappear {
                packageScrollRequestTask?.cancel()
                packageScrollRequestTask = nil
                viewportScrollTask?.cancel()
            }
            .navigationBarTitleDisplayMode(.inline)
            .navigationTitle(showsThreadToolbar ? title : "")
            .toolbar {
                if showsThreadToolbar { threadActionsToolbar }
            }
            .task(id: sessionID) {
                AnalyticsService.shared.log(.threadOpened, parameters: [
                    "session_id": sessionID,
                ])
                await runThreadLoadingGate()
            }
            .task(id: legacySubscriptionSession) {
                guard let session = legacySubscriptionSession else { return }
                await state.subscribe(to: session, automaticallyLoadHistory: isAgentConversation)
                if !isAgentConversation { await refreshDiffBanner() }
            }
            .task(id: activeAgentRelayTarget) {
                guard let target = activeAgentRelayTarget else { return }
                await state.followAgentRelay(target)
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
            .jsonUIMiniAppPresentation()
            .environment(\.onJSONUIAction) { action in
                MobileHaptics.buttonTap()
                presentedCardDetail = MobileCardDetailTarget(
                    action: action,
                    scope: .macWorkspace,
                    scopeID: state.pairedDesktopPubkey
                )
            }
            .sheet(item: $presentedCardDetail) { target in
                MobileCardDetailSheet(target: target, currentAccountID: nil) {
                    presentedCardDetail = nil
                }
                .environmentObject(state)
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

    private var visibleAssistantReply: VisibleAssistantReply? {
        let peer = state.pairedDesktopPubkey
        let path = state.activePathByDesktop[peer] ?? .relay
        guard scenePhase == .active, isNearBottom, !shouldShowThreadLoading,
              isAgentConversation || !isInitialMessageListHidden,
              state.isPaired, state.connectionState == .connected || path != .relay,
              !MobileDraftSessionID.isDraft(resolvedSessionID) else { return nil }
        let turn = messages.reversed().prefix { $0.role != .user }.reversed()
        guard let message = AssistantReplyReceipt.latestTextMessage(in: turn) else { return nil }
        var receipts = [AssistantReplyReceipt(messageID: message.id, text: message.content)]
        if isAgentConversation || attachmentAgent != nil {
            receipts += ChatTranscriptListItem.agentReplyReceipts(in: [message])
        }
        return VisibleAssistantReply(peer: peer, receipts: receipts)
    }

    private struct VisibleAssistantReply: Equatable {
        let peer: String
        let receipts: [AssistantReplyReceipt]
    }

    // MARK: - Active Thread Layout

    private var activeThreadLayout: some View {
        // Give the Agent transcript its actual viewport. Measuring a floating
        // photo composer would resize its bottom row throughout the send.
        let layout = isAgentConversation
            ? AnyLayout(VStackLayout(spacing: 0))
            : AnyLayout(ZStackLayout(alignment: .bottom))
        return layout {
            MobileChatTranscript(
                state: state,
                snapshot: MobileChatTranscriptSnapshot(
                    peer: state.pairedDesktopPubkey,
                    agentConversation: isAgentConversation,
                    sessionID: resolvedSessionID,
                    messages: messages,
                    isLoadingPrevious: isLoadingMore,
                    showsEndLoading: shouldShowEndLoadingIndicator,
                    pendingMessages: pendingMessages,
                    permissions: sessionPermissions,
                    isStreaming: isStreaming,
                    isThinking: isThinking,
                    shouldScrollToBottom: packageShouldScrollToBottom,
                    scrollToBottomAnimated: packageScrollAnimated,
                    hasMorePrevious: didSettleInitialScroll
                        && state.hasMoreMessages(sessionID: sessionID)
                        && !state.isLoadingMoreMessages(sessionID: sessionID),
                    tailSpacer: isAgentConversation ? 36 : minTailSpacer
                ),
                isAtBottom: $isNearBottom,
                loadMorePrevious: loadMorePreviousMessages,
                pendingAttachment: attachmentAgent == nil ? nil : attachmentDraft,
                agentActions: isAgentConversation ? agentConversationActions : nil,
                respondToPermission: respondToPermission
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
                isAgentConversation ? CGRect(origin: .zero, size: proxy.size) : proxy.frame(in: .global)
            } action: { oldRect, rect in
                if isAgentConversation {
                    // Follow once the keyboard or expanding composer settles. A
                    // send expands the viewport and cancels any outstanding follow.
                    viewportScrollTask?.cancel()
                    if rect.height < oldRect.height, isNearBottom {
                        viewportScrollTask = Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(100))
                            // The viewport shrink can temporarily move the bottom
                            // beyond the visible bounds. Preserve the decision made
                            // before the keyboard appeared.
                            guard !Task.isCancelled else { return }
                            requestPackageScrollToBottom(reason: "composer")
                        }
                    }
                    return
                }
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
                    if !isNearBottom { requestPackageScrollToBottom(reason: "send") }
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
            .onChange(of: pendingMessages) { old, pending in
                // The list already follows an appended outgoing row at the bottom.
                guard let sent = pending.last, !old.contains(sent), !isNearBottom else { return }
                requestPackageScrollToBottom(reason: "send")
            }
            .onChange(of: sessionPermissions.map(\.id)) { old, ids in
                // Someone reading earlier messages keeps their place and gets
                // the banner above the composer instead.
                guard !Set(ids).isSubset(of: old), isNearBottom else { return }
                requestPackageScrollToBottom(reason: "permission")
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
                            .padding(.bottom, isAgentConversation ? 12 : scrollToBottomButtonBottomPadding)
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
                if !sessionPermissions.isEmpty, !isNearBottom {
                    permissionBanner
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
                    sessionID: sessionID,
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
            .animation(.easeInOut(duration: 0.2), value: !sessionPermissions.isEmpty && !isNearBottom)
            .animation(.easeInOut(duration: 0.2), value: pendingPlans.count)
            .animation(.easeInOut(duration: 0.2), value: shouldShowDiffBanner)
            .background(Color.clear)
            .zIndex(2)
            .onGeometryChange(for: CGFloat.self) { proxy in
                isAgentConversation ? 0 : proxy.frame(in: .global).minY
            } action: { newValue in
                // Sub-point jitter while the keyboard animates or the field
                // grows would otherwise re-render the whole thread every frame.
                guard abs(newValue - composerMinY) > 0.5 else { return }
                composerMinY = newValue
            }
        }
        .mobileProjectMentionOverlay()
        .overlay(alignment: .bottom) {
            if !pendingMessages.isEmpty {
                // Neither placeholder may cover a message that is still sending.
                EmptyView()
            } else if shouldShowThreadLoading {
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
                        Task { await state.subscribe(to: resolvedSessionID, automaticallyLoadHistory: isAgentConversation) }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.background)
                .zIndex(3)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-screen")
        .environment(\.openURL, OpenURLAction { url in
            if state.openLinkedThread(url) { return .handled }
            if let link = LocalFileLink.parse(url) {
                presentedFileLink = link
                return .handled
            }
            return .systemAction
        })
    }

    /// What the user sent that the transcript doesn't have from the Mac yet.
    private var pendingMessages: [MobileChatTranscriptSnapshot.PendingMessage] {
        guard let attachmentAgent else { return [] }
        var pending = state.agentOutbox.messages(for: attachmentAgent.id).map { ($0.sentAt, $0.id, false) }
        if let attachment = attachmentDraft.pending { pending.append((attachment.sentAt, attachment.id, true)) }
        guard !pending.isEmpty else { return [] }
        let messages = messages
        return pending
            .filter { entry in !messages.contains { $0.id == entry.1 } }
            .sorted { $0.0 < $1.0 }
            .map { .init(id: $0.1, isAttachment: $0.2) }
    }

    private var syncedPendingAttachmentID: UUID? {
        guard let pending = attachmentDraft.pending,
              messages.contains(where: { $0.id == pending.id }) else { return nil }
        return pending.id
    }

    private var shouldShowEndLoadingIndicator: Bool {
        // A turn waiting for approval isn't working.
        !isAgentConversation && sessionPermissions.isEmpty
            && (isStreaming || (isThreadLoadingMessages && messages.isEmpty))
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

    func respondToPermission(_ confirmation: PendingConfirmationPayload, _ decision: MobilePermissionDecision) async -> Bool {
        do {
            try await state.respondToConfirmation(
                id: confirmation.id, confirmed: decision != .deny, always: decision == .allowAlways
            )
            return true
        } catch {
            MobileHaptics.connectionError()
            confirmationError = String(localized: "Couldn’t send your decision to your Mac. Reconnect and try again.")
            return false
        }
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


}
