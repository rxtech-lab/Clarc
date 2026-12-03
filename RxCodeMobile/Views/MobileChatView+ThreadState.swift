import RxCodeCore
import RxCodeSync
import SwiftUI

extension MobileChatView {
    var messages: [ChatMessage] {
        state.messages(sessionID: sessionID)
    }

    var currentProjectID: UUID? {
        state.sessionSummary(sessionID: sessionID)?.projectId
    }

    var browserLaunchURL: URL? {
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
    var threadSummary: MobileThreadSummary? {
        state.threadSummary(sessionID: sessionID)
    }

    var resolvedSessionID: String {
        state.resolveSessionID(sessionID)
    }

    var isStreaming: Bool {
        state.isSessionStreaming(sessionID)
    }

    var isThinking: Bool {
        state.isSessionThinking(sessionID)
    }

    var isLoadingMore: Bool {
        state.isLoadingMoreMessages(sessionID: sessionID)
    }

    var isThreadLoadingMessages: Bool {
        state.isLoadingThreadMessages(sessionID: sessionID)
    }

    var shouldShowThreadLoading: Bool {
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

    /// Desktop prompts for this thread that open as a native alert.
    var sessionConfirmations: [PendingConfirmationPayload] {
        state.pendingConfirmations(sessionID: sessionID).filter { $0.permission == nil }
    }

    /// Tool permission requests for this thread, shown as cards in the message list.
    var sessionPermissions: [PendingConfirmationPayload] {
        state.pendingConfirmations(sessionID: sessionID).filter { $0.permission != nil }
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

    func refreshDiffBanner() async {
        guard !MobileDraftSessionID.isDraft(resolvedSessionID) else { return }
        await state.requestThreadChanges(sessionID: resolvedSessionID)
    }
}
