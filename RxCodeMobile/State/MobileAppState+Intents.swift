import Foundation
import Combine
import CryptoKit
import RxCodeCore
import RxCodeChatKit
import RxCodeSync
import SwiftUI
import UIKit
import os.log
extension MobileAppState {
    func resolveSessionID(_ sessionID: String) -> String {
        var current = sessionID
        var seen: Set<String> = []
        while let next = sessionIDRedirects[current], !seen.contains(next) {
            seen.insert(current)
            current = next
        }
        return current
    }

    func messages(sessionID: String) -> [ChatMessage] {
        messagesBySession[resolveSessionID(sessionID)] ?? []
    }

    func sessionSummary(sessionID: String) -> SessionSummary? {
        let resolved = resolveSessionID(sessionID)
        return sessions.first { $0.id == resolved }
    }

    func threadSummary(sessionID: String) -> MobileThreadSummary? {
        let resolved = resolveSessionID(sessionID)
        return threadSummaries.first { $0.sessionId == resolved }
    }

    @discardableResult
    func sendUserMessage(
        _ text: String,
        sessionID: String,
        resumeInterruptedTurn: Bool? = nil,
        referencedProjectIDs: [UUID] = [],
        referencedCloudProjectIDs: [String] = []
    ) async -> Bool {
        guard isPaired else { return false }
        let payload = UserMessagePayload(
            sessionID: resolveSessionID(sessionID),
            text: text,
            resumeInterruptedTurn: resumeInterruptedTurn,
            referencedProjectIDs: referencedProjectIDs,
            referencedCloudProjectIDs: referencedCloudProjectIDs
        )
        do {
            try await client.send(.userMessage(payload), toHex: pairedDesktopPubkey)
            return true
        } catch {
            logger.error("[Chat] user message send failed session=\(payload.sessionID, privacy: .public) connection=\(String(describing: self.connectionState), privacy: .public): \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    func cancelStream(sessionID: String) async {
        guard isPaired else { return }
        let payload = CancelStreamPayload(sessionID: resolveSessionID(sessionID))
        try? await client.send(.cancelStream(payload), toHex: pairedDesktopPubkey)
    }

    func queueMessageAction(sessionID: String, queuedID: UUID, text: String?, interrupt: Bool) async throws {
        guard isPaired else { throw URLError(.notConnectedToInternet) }
        let payload = QueueMessageActionPayload(sessionID: resolveSessionID(sessionID), queuedMessageID: queuedID,
                                                text: text, interrupt: interrupt ? true : nil)
        try await client.send(.queueMessageAction(payload), toHex: pairedDesktopPubkey)
    }

    func removeQueuedMessage(sessionID: String, queuedID: UUID) async {
        guard isPaired else { return }
        let payload = RemoveQueuedMessagePayload(sessionID: resolveSessionID(sessionID), queuedMessageID: queuedID)
        try? await client.send(.removeQueuedMessage(payload), toHex: pairedDesktopPubkey)
    }

    /// True iff the desktop reports the given session as actively streaming.
    func isSessionStreaming(_ sessionID: String) -> Bool {
        sessions.first(where: { $0.id == resolveSessionID(sessionID) })?.isStreaming ?? false
    }

    /// True iff the desktop reports the given session as currently producing
    /// reasoning/thinking tokens.
    func isSessionThinking(_ sessionID: String) -> Bool {
        thinkingSessions.contains(resolveSessionID(sessionID))
    }

    /// Whether the given session has messages older than the loaded window.
    func hasMoreMessages(sessionID: String) -> Bool {
        sessionsWithMoreMessages.contains(resolveSessionID(sessionID))
    }

    /// Whether an older page is currently being fetched for the given session.
    func isLoadingMoreMessages(sessionID: String) -> Bool {
        loadingMoreSessions.contains(resolveSessionID(sessionID))
    }

    /// Whether the initial message window for a newly opened thread is still
    /// being refreshed from the desktop.
    func isLoadingThreadMessages(sessionID: String) -> Bool {
        pendingThreadMessageRequest?.sessionID == resolveSessionID(sessionID)
    }

    func finishLoadingThreadMessages(for sessionID: String) {
        if pendingThreadMessageRequest?.sessionID == sessionID { pendingThreadMessageRequest = nil }
    }

    /// Mirror of the desktop's per-session queue, surfaced via `SessionSummary`.
    func queuedMessages(sessionID: String) -> [QueuedUserMessage] {
        sessions.first(where: { $0.id == resolveSessionID(sessionID) })?.queuedMessages ?? []
    }

    /// Image sends receive the created session ID directly. Text-only sends
    /// continue to discover the new session through the desktop snapshot.
    func requestNewSession(
        projectID: UUID,
        initialText: String? = nil,
        agentProvider: AgentProvider? = nil,
        model: String? = nil,
        effort: String? = nil,
        permissionMode: PermissionMode? = nil,
        planMode: Bool = false,
        attachmentFiles: [MobileAgentAttachmentDraft.File],
        progress: @escaping @MainActor (Int64, Int64) -> Void
    ) async throws -> String? {
        guard isPaired else { throw URLError(.notConnectedToInternet) }
        let peer = pairedDesktopPubkey
        let payload = NewSessionRequestPayload(
            projectID: projectID,
            initialText: initialText,
            selectedAgentProvider: agentProvider,
            selectedModel: model,
            selectedACPClientId: desktopSettings?.selectedACPClientId,
            selectedEffort: effort,
            permissionMode: permissionMode,
            planMode: planMode
        )
        guard !attachmentFiles.isEmpty else {
            try await client.send(.newSessionRequest(payload), toHex: peer)
            return nil
        }

        let total = attachmentFiles.reduce(Int64(0)) { $0 + $1.encryptedByteCount }
        var uploaded: Int64 = 0
        var references: [AgentAttachmentReference] = []
        var tickets: [String] = []
        progress(0, total)
        do {
            for (index, file) in attachmentFiles.enumerated() {
                let data = try await file.dataForUpload(peer: peer, messageID: payload.clientRequestID, index: index)
                guard isPaired, pairedDesktopPubkey == peer else { throw URLError(.networkConnectionLost) }
                let response = try await performAgentRequest(.init(operation: .attachmentService, attachmentService: .register(size: file.byteCount)))
                guard let registration = response.registration else { throw AgentAttachmentTransfer.TransferError.invalid }
                tickets.append(registration.ticket)
                let offset = uploaded
                let reference = try await AgentAttachmentTransfer.upload(data, filename: file.name, registration: registration) { sent, _ in
                    Task { @MainActor in
                        let cumulative = min(total, offset + sent)
                        guard cumulative > uploaded else { return }
                        uploaded = cumulative
                        progress(uploaded, total)
                    }
                }
                references.append(reference)
                uploaded = offset + file.encryptedByteCount
                progress(uploaded, total)
            }
            guard isPaired, pairedDesktopPubkey == peer else { throw URLError(.networkConnectionLost) }
            var request = AgentRequestPayload(clientRequestID: payload.clientRequestID, operation: .startThreadWithAttachments,
                                              attachments: references)
            request.newSession = payload
            let result = try await performAgentRequest(request, timeout: .seconds(150))
            guard isPaired, pairedDesktopPubkey == peer else { throw URLError(.networkConnectionLost) }
            guard let id = result.sessionID else { throw MobileAgentRequestError.failed(String(localized: "Your Mac couldn't start the thread.")) }
            return resolveSessionID(id)
        } catch {
            uploaded = total // Ignore any trailing URLSession progress callbacks.
            for ticket in tickets { await AgentAttachmentTransfer.discard(ticket: ticket) }
            throw error
        }
    }

    func requestRemoteFolder(path: String? = nil, includeFiles: Bool = false) async {
        guard isPaired else { return }
        let request = FolderTreeRequestPayload(path: path, depth: 1, includeFiles: includeFiles)
        pendingFolderTreeRequestID = request.clientRequestID
        remoteFolderIsLoading = true
        remoteFolderError = nil
        do {
            try await client.send(.folderTreeRequest(request), toHex: pairedDesktopPubkey)
        } catch {
            pendingFolderTreeRequestID = nil
            remoteFolderIsLoading = false
            remoteFolderError = error.localizedDescription
        }
    }

    func createProjectFromRemoteFolder(path: String) async {
        guard isPaired else { return }
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let request = CreateProjectRequestPayload(path: trimmed)
        pendingCreateProjectRequestID = request.clientRequestID
        remoteProjectCreateInFlight = true
        remoteProjectCreateError = nil
        do {
            try await client.send(.createProjectRequest(request), toHex: pairedDesktopPubkey)
        } catch {
            pendingCreateProjectRequestID = nil
            remoteProjectCreateInFlight = false
            remoteProjectCreateError = error.localizedDescription
        }
    }

    /// Delete a project on the desktop. Optimistically drops it from local state
    /// so the UI updates immediately; the desktop performs the cascading delete
    /// (sessions, search index, memory) and confirms via `deleteProjectResult`.
    /// On failure the next snapshot restores the project.
    func deleteProject(projectID: UUID) async {
        guard isPaired else { return }
        let request = DeleteProjectRequestPayload(projectID: projectID)
        pendingDeleteProjectRequestID = request.clientRequestID
        remoteProjectDeleteError = nil

        // Optimistic local removal — drop the project and its sessions.
        projects.removeAll { $0.id == projectID }
        sessions.removeAll { $0.projectId == projectID }

        do {
            try await client.send(.deleteProjectRequest(request), toHex: pairedDesktopPubkey)
        } catch {
            pendingDeleteProjectRequestID = nil
            remoteProjectDeleteError = error.localizedDescription
            // Re-sync to restore the optimistically removed project.
            await requestSnapshot()
        }
    }

    // MARK: - Plan mode

    /// Plan cards for a session, derived live from the synced messages using the
    /// shared `PlanLogic` — the same `ExitPlanMode` detection the desktop chat
    /// uses. Superseded plans (re-emitted within the same turn) are dropped so
    /// only actionable cards surface.
    func pendingPlans(sessionID: String) -> [PendingPlan] {
        let messages = messagesBySession[resolveSessionID(sessionID)] ?? []
        var plans: [PendingPlan] = []
        for message in messages {
            for block in message.blocks {
                guard let toolCall = block.toolCall,
                      PlanLogic.isExitPlanMode(toolCall) else { continue }
                if PlanLogic.isSupersededExitPlanMode(
                    toolCall: toolCall, in: message, allMessages: messages
                ) { continue }
                let markdown = PlanLogic.renderMarkdown(for: toolCall, in: message) ?? ""
                let decided = PlanLogic.isPlanDecided(toolCall)
                plans.append(PendingPlan(
                    toolCallId: toolCall.id,
                    markdown: markdown,
                    isStreaming: !decided && markdown.isEmpty && message.isStreaming,
                    isDecided: decided,
                    decisionSummary: decided ? toolCall.result : nil
                ))
            }
        }
        return plans
    }

    /// Send the user's plan decision to the desktop, which resolves the CLI
    /// `ExitPlanMode` hook via `respondToPlanDecision`. No optimistic mutation —
    /// the desktop broadcasts the updated `toolCall.result` back through the
    /// normal session-update sync, so the banner and chat reconcile from that.
    func respondToPlanDecision(
        toolUseID: String,
        sessionID: String,
        action: PlanDecisionAction
    ) async {
        guard isPaired else { return }
        let payload = PlanDecisionPayload(
            toolUseID: toolUseID,
            sessionID: resolveSessionID(sessionID),
            decision: action
        )
        try? await client.send(.planDecision(payload), toHex: pairedDesktopPubkey)
    }

    // MARK: - Thread lifecycle actions

    /// Rename a thread. The local title is updated optimistically; the desktop
    /// confirms via the next snapshot / session update.
    func renameThread(sessionID: String, title: String) async {
        let sessionID = resolveSessionID(sessionID)
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        replaceSession(sessionID: sessionID) { current in
            SessionSummary(
                id: current.id,
                projectId: current.projectId,
                title: trimmed,
                updatedAt: current.updatedAt,
                isPinned: current.isPinned,
                isArchived: current.isArchived,
                isStreaming: current.isStreaming,
                attention: current.attention,
                progress: current.progress,
                queuedMessages: current.queuedMessages,
                queuedSendMode: current.queuedSendMode
            )
        }
        await sendThreadAction(sessionID: sessionID, action: .rename, newTitle: trimmed)
    }

    /// Archive a thread. Optimistically flips `isArchived` so the row drops out
    /// of the active list right away.
    func archiveThread(sessionID: String) async {
        let sessionID = resolveSessionID(sessionID)
        finishLoadingThreadMessages(for: sessionID)
        replaceSession(sessionID: sessionID) { current in
            SessionSummary(
                id: current.id,
                projectId: current.projectId,
                title: current.title,
                updatedAt: current.updatedAt,
                isPinned: current.isPinned,
                isArchived: true,
                isStreaming: current.isStreaming,
                attention: current.attention,
                progress: current.progress,
                queuedMessages: current.queuedMessages,
                queuedSendMode: current.queuedSendMode
            )
        }
        await sendThreadAction(sessionID: sessionID, action: .archive)
    }

    /// Delete a thread. Optimistically drops it from local state.
    func deleteThread(sessionID: String) async {
        let sessionID = resolveSessionID(sessionID)
        forgetThreadHistory(sessionID: sessionID)
        await sendThreadAction(sessionID: sessionID, action: .delete)
    }

    func forgetThreadHistory(sessionID: String) {
        sessions.removeAll { $0.id == sessionID }
        messagesBySession.removeValue(forKey: sessionID)
        restoredThreadHistories.remove(sessionID)
        agentRelayHistory.removeValue(forKey: sessionID)
        automaticHistorySessions.remove(sessionID)
        dirtyThreadHistories.remove(sessionID)
        threadHistoryAnchors.removeValue(forKey: sessionID)
        if isPaired { agentHistoryCache.remove(peer: pairedDesktopPubkey, session: sessionID) }
        sessionsWithMoreMessages.remove(sessionID)
        loadingMoreSessions.remove(sessionID)
        finishLoadingThreadMessages(for: sessionID)
        if activeSessionID == sessionID { activeSessionID = nil }
    }

    func replaceSession(sessionID: String, _ transform: (SessionSummary) -> SessionSummary) {
        let sessionID = resolveSessionID(sessionID)
        guard let index = sessions.firstIndex(where: { $0.id == sessionID }) else { return }
        sessions[index] = transform(sessions[index])
    }

    func sendThreadAction(
        sessionID: String,
        action: ThreadActionRequestPayload.Action,
        newTitle: String? = nil
    ) async {
        let sessionID = resolveSessionID(sessionID)
        guard isPaired else {
            logger.error("[ThreadAction] not paired — dropping action=\(action.rawValue, privacy: .public)")
            return
        }
        let payload = ThreadActionRequestPayload(
            sessionID: sessionID,
            action: action,
            newTitle: newTitle
        )
        do {
            try await client.send(.threadActionRequest(payload), toHex: pairedDesktopPubkey)
            logger.info("[ThreadAction] sent action=\(action.rawValue, privacy: .public) thread=\(sessionID, privacy: .public)")
        } catch {
            logger.error("[ThreadAction] send failed action=\(action.rawValue, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Tell the desktop to switch the project to an existing local branch.
    /// Returns immediately; the eventual snapshot broadcast carries the new
    /// `currentBranch` and any error surfaces via `lastBranchOpError`.
    func switchProjectBranch(projectID: UUID, branch: String) async {
        guard isPaired else { return }
        let request = BranchOpRequestPayload(
            projectID: projectID,
            operation: .switchExisting,
            branch: branch
        )
        await sendBranchOp(request)
    }

    /// Tell the desktop to create a new branch off the current branch. When
    /// `useWorktree` is true (the default), the desktop creates an isolated Git
    /// worktree and parks it against the project so the next new-thread request
    /// spawns into it. When false, the desktop creates the branch and checks it
    /// out in the project root instead.
    func createProjectBranch(projectID: UUID, branch: String, useWorktree: Bool = true) async {
        guard isPaired else { return }
        let request = BranchOpRequestPayload(
            projectID: projectID,
            operation: .createNew,
            branch: branch,
            useWorktree: useWorktree
        )
        await sendBranchOp(request)
    }

    /// Tell the desktop to run `git init` at the project's root. The eventual
    /// snapshot broadcast carries the freshly-initialized branch.
    func initProjectGit(projectID: UUID) async {
        guard isPaired else { return }
        let request = BranchOpRequestPayload(
            projectID: projectID,
            operation: .initGit,
            branch: ""
        )
        await sendBranchOp(request)
    }

    /// Send a branch op and track it until the desktop acknowledges it. A failed
    /// send is untracked right away; otherwise its spinner (and the new-thread
    /// sheet's wait for pending branch ops) would never clear.
    private func sendBranchOp(_ request: BranchOpRequestPayload) async {
        inFlightBranchOps.insert(request.clientRequestID)
        do {
            try await client.send(.branchOpRequest(request), toHex: pairedDesktopPubkey)
        } catch {
            inFlightBranchOps.remove(request.clientRequestID)
            lastBranchOpError = String(localized: "Failed to reach your Mac: \(error.localizedDescription)")
            logger.error("[Branch] op send failed operation=\(String(describing: request.operation), privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    func clearBranchOpError() {
        lastBranchOpError = nil
    }

    /// Block until every in-flight branch op has been acknowledged by the
    /// desktop (or the timeout elapses). The new-thread sheet calls this
    /// before firing `requestNewSession` so the desktop has finished parking
    /// the picked branch's worktree into `mobilePendingWorktrees` before the
    /// session spawns — otherwise the two payloads race and the new thread
    /// lands at the project root instead of on the picked branch.
    func waitForPendingBranchOps(timeout: Duration = .seconds(5)) async {
        guard !inFlightBranchOps.isEmpty else { return }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !inFlightBranchOps.isEmpty {
            if clock.now >= deadline { return }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    func reportAssistantRepliesRead(_ receipts: [AssistantReplyReceipt], to peer: String) async {
        guard !receipts.isEmpty, peer == pairedDesktopPubkey else { return }
        try? await client.send(.assistantRepliesRead(.init(receipts: receipts)), toHex: peer)
    }

    func subscribe(to sessionID: String?, automaticallyLoadHistory: Bool = false) async {
        let sessionID = sessionID.map(resolveSessionID)
        activeSessionID = sessionID
        guard isPaired else {
            pendingThreadMessageRequest = nil
            return
        }
        let requestID = UUID()
        pendingThreadMessageRequest = sessionID.map { (requestID, $0) }
        let finishIfPending: (MobileAppState) -> Void = { state in
            if state.pendingThreadMessageRequest?.id == requestID { state.pendingThreadMessageRequest = nil }
        }
        if sessionID != nil {
            scheduleTimeout(.seconds(30), perform: finishIfPending)
        }
        if let sessionID, !MobileDraftSessionID.isDraft(sessionID) {
            if automaticallyLoadHistory { automaticHistorySessions.insert(sessionID) }
            let peer = pairedDesktopPubkey
            await restoreThreadHistory(session: sessionID, peer: peer)
            guard !Task.isCancelled, pairedDesktopPubkey == peer, activeSessionID == sessionID else {
                finishIfPending(self)
                return
            }
        }
        let payload = SubscribeSessionPayload(sessionID: sessionID)
        do {
            try await client.send(.subscribeSession(payload), toHex: pairedDesktopPubkey)
        } catch {
            finishIfPending(self)
        }
    }
}
