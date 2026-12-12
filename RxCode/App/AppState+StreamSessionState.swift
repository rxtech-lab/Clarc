import Foundation
import RxCodeChatKit
import RxCodeCore
import RxCodeSync

extension AppState {
    // MARK: - Stream Processing

    func stateForSession(_ key: String) -> SessionStreamState {
        sessionStates[key] ?? SessionStreamState()
    }

    func updateState(_ key: String, _ mutate: (inout SessionStreamState) -> Void) {
        let wasStreaming = sessionStates[key]?.isStreaming ?? false
        defer {
            if let state = sessionStates[key], wasStreaming != state.isStreaming,
               let owner = agentContext(forSession: key), owner.agent.petLookId != nil {
                if !mobileSyncObservers.isEmpty { scheduleAgentHubBroadcast() }
                if owner.role == .conversation,
                   let message = AgentConversationProjection.visibleMessages(Array(state.messages.suffix(12)))
                       .last(where: { $0.role == (state.isStreaming ? .user : .assistant) }) {
                    PetController.shared.react(to: message.content, agent: owner.agent, in: self,
                                               fallback: state.isStreaming ? "thinking" : "happy")
                }
            }
        }
        let prevMessages = sessionStates[key]?.messages ?? []
        let prevThinking = sessionStates[key]?.isThinking ?? false
        guard var state = sessionStates[key] else {
            var fresh = SessionStreamState()
            mutate(&fresh)
            sessionStates[key] = fresh
            broadcastMobileMessageDiff(sessionKey: key, prev: prevMessages, next: fresh.messages, isStreaming: fresh.isStreaming)
            broadcastMobileThinkingChange(sessionKey: key, prev: prevThinking, next: fresh.isThinking, isStreaming: fresh.isStreaming)
            return
        }
        mutate(&state)
        sessionStates[key] = state
        broadcastMobileMessageDiff(sessionKey: key, prev: prevMessages, next: state.messages, isStreaming: state.isStreaming)
        broadcastMobileThinkingChange(sessionKey: key, prev: prevThinking, next: state.isThinking, isStreaming: state.isStreaming)
    }

    /// Mirror `isThinking` transitions to paired mobile devices so the remote
    /// streaming indicator can show a "Thinking…" label. Only fires on an
    /// actual change — the flag flips repeatedly within a turn and we don't
    /// want to flood the relay with redundant updates.
    func broadcastMobileThinkingChange(sessionKey: String, prev: Bool, next: Bool, isStreaming: Bool) {
        guard prev != next, !MobileSyncService.shared.pairedDevices.isEmpty else { return }
        MobileSyncService.shared.broadcastSessionUpdate(
            sessionID: sessionKey,
            kind: .statusChanged,
            message: nil,
            isStreaming: isStreaming,
            isThinking: next
        )
    }

    func finalizeStreamSession(
        for sessionKey: String,
        trackUnreadCompletion: Bool = false,
        interrupted: Bool = false,
        extraMutations: ((inout SessionStreamState) -> Void)? = nil
    ) {
        flushPendingUpdates(for: sessionKey, forceText: true)
        let reportContext = sessionStates[sessionKey]?.activeStreamId.flatMap(agentReport(id:))
        let reportLink = reportContext.flatMap { agentJob(id: $0.jobID)?.sessionKey }.flatMap(threadDeepLink(for:))
        settleTurn(sessionID: sessionKey, interrupted: interrupted)
        updateState(sessionKey) { state in
            state.flushTask?.cancel()
            state.flushTask = nil
            state.isStreaming = false
            state.isThinking = false
            state.needsNewMessage = false
            state.activeStreamId = nil
            state.streamTask = nil
            state.activeToolId = nil
            state.activeToolInputBuffer = ""
            state.textDeltaBuffer = ""
            state.pendingToolResults.removeAll()
            state.computerUseWindows.removeAll()
            state.lastStreamEventDate = nil
            state.pendingAssistantMessageID = nil
            state.liveBackgroundTaskIds.removeAll()
            state.pendingSteers.removeAll()

            if trackUnreadCompletion {
                state.hasUncheckedCompletion = !isViewingChat(sessionKey)
            }
            extraMutations?(&state)

            let lastStreamingIdx = state.messages.indices.reversed().first {
                state.messages[$0].role == .assistant && state.messages[$0].isStreaming
            }
            for idx in state.messages.indices.reversed() where state.messages[idx].role == .assistant {
                let wasStreaming = idx == lastStreamingIdx || state.messages[idx].isStreaming
                let hasIncompleteTool = state.messages[idx].blocks.contains {
                    guard let tc = $0.toolCall else { return false }
                    return tc.result == nil && !tc.isKeepAlways
                }
                guard wasStreaming || hasIncompleteTool else { continue }
                state.messages[idx].isStreaming = false
                if idx == lastStreamingIdx {
                    state.messages[idx].isResponseComplete = !interrupted
                    if let start = state.streamingStartDate {
                        state.messages[idx].duration = Date().timeIntervalSince(start)
                    }
                }
                if interrupted {
                    state.messages[idx].markStreamInterrupted()
                } else {
                    state.messages[idx].finalizeToolCalls()
                }
                Self.stripNoOpText(at: idx, in: &state.messages)
                Self.ensureJSONUIPlainTextSummary(at: idx, in: &state.messages)
            }
            if !interrupted, let report = reportContext?.report, let reportLink,
               let index = state.messages.lastIndex(where: { $0.id == report.replyMessageID && !$0.isError }) {
                let destination = reportLink.url.absoluteString
                let label = switch report.kind {
                case .approval: String(localized: "Review approval")
                case .question where report.approvalID != nil: String(localized: "View question")
                default: String(localized: "Open thread")
                }
                let reply = state.messages[index...].prefix { $0.role == .assistant }
                if reply.contains(where: \.usesAgentMessagingTools) {
                    // The user sees only messaging calls, so the link becomes one more message.
                    let sent = AgentConversationProjection.visibleMessages(Array(reply)).map(\.content).joined(separator: "\n")
                    if let last = reply.indices.last(where: { !state.messages[$0].isError }),
                       reply.contains(where: { $0.toolCalls.contains { AgentMessagingTool.text(of: $0) != nil } }),
                       !sent.contains("](\(destination))") {
                        state.messages[last].blocks.append(.toolCall(ToolCall(
                            id: "report-link-\(UUID().uuidString)", name: AgentMessagingTool.Kind.text.rawValue,
                            input: ["text": .string("[\(label)](\(destination))")], result: "Sent.", isError: false
                        )))
                    }
                } else {
                    let text = state.messages[index].content.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty, AgentMessageMarkup.parseTapback(text) == nil,
                       !text.contains("](\(destination))") {
                        state.messages[index].blocks.append(.text("[\(label)](\(destination))"))
                    }
                }
            }
            state.streamingStartDate = nil
        }
        broadcastMobileSessionStatus(sessionID: sessionKey, kind: .streamingFinished)
        Task { @MainActor [weak self] in
            await self?.flushNextQueuedMessageIfNeeded(sessionID: sessionKey)
        }
    }
}

/// Resumes a single waiting `awaitSessionRename` caller. Same single-shot
/// pattern as `StreamCompletionWaiter` — guards against double-resume in the
/// race between the rename notification and the timeout task.
@MainActor
final class SessionRenameWaiter {
    private var continuation: CheckedContinuation<String?, Never>?

    init(continuation: CheckedContinuation<String?, Never>) {
        self.continuation = continuation
    }

    func resume(with value: String?) {
        guard let cont = continuation else { return }
        continuation = nil
        cont.resume(returning: value)
    }
}

/// Resumes a single waiting `awaitStreamCompletion` caller. The class wrapper
/// guards against double-resume in the race between `recordStreamCompletion`
/// and the timeout task: whichever fires first wins, and the other becomes a
/// no-op when it finds the continuation already consumed.
@MainActor
final class StreamCompletionWaiter {
    private var continuation: CheckedContinuation<AppState.StreamCompletion?, Never>?
    let acceptsPartial: Bool

    init(
        continuation: CheckedContinuation<AppState.StreamCompletion?, Never>,
        acceptsPartial: Bool
    ) {
        self.continuation = continuation
        self.acceptsPartial = acceptsPartial
    }

    func resume(with value: AppState.StreamCompletion?) {
        guard let cont = continuation else { return }
        continuation = nil
        cont.resume(returning: value)
    }
}
