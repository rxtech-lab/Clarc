import Foundation
import os
import RxCodeChatKit
import RxCodeCore

// MARK: - Agents: one intake for everything the user sends

extension AppState {
    /// Takes a message for the agent's ongoing conversation, from this Mac or a
    /// phone. It appears at once; the agent reads it together with whatever
    /// follows within the pause. Returns the conversation.
    ///
    /// Messages are taken in the order they arrive. `attachments` runs in that
    /// order too, so a text sent after a photo waits for the photo to download.
    /// A message id seen before is a retry and changes nothing.
    @discardableResult
    func receiveAgentMessage(
        _ agentID: UUID, text: String, displayText: String? = nil, messageID: UUID = UUID(),
        referencedProjectIDs: [UUID]? = nil,
        attachments: @escaping @MainActor () async throws -> [Attachment] = { [] }
    ) async throws -> String {
        guard !agentsClearingMessages.contains(agentID) else { throw AgentHubError.clearingMessages }
        let receivedAt = agentIntakeNow()
        let previous = agentIntakeTail[agentID]
        let token = UUID()
        agentIntakeArrivals[agentID, default: [:]][token] = receivedAt
        scheduleAgentBatchCutoff(agentID)
        let task = Task { [weak self] () throws -> String in
            _ = await previous?.result
            guard let self else { throw CancellationError() }
            defer {
                agentIntakeArrivals[agentID]?[token] = nil
                if agentIntakeArrivals[agentID]?.isEmpty == true {
                    agentIntakeArrivals[agentID] = nil
                    agentIntakeTail[agentID] = nil
                }
                scheduleAgentBatchCutoff(agentID)
            }
            return try await takeAgentMessage(
                agentID, text: text, displayText: displayText, messageID: messageID, receivedAt: receivedAt,
                referencedProjectIDs: referencedProjectIDs, attachments: attachments
            )
        }
        agentIntakeTail[agentID] = task
        return try await task.value
    }

    private func takeAgentMessage(
        _ agentID: UUID, text: String, displayText: String?, messageID: UUID, receivedAt: Date,
        referencedProjectIDs: [UUID]? = nil,
        attachments: @MainActor () async throws -> [Attachment]
    ) async throws -> String {
        guard let agent = agentProfile(id: agentID), !agentsBeingDeleted.contains(agentID) else { throw AgentHubError.unknownAgent }
        if let known = agentMessageBatches.first(where: { $0.agentId == agentID && $0.contains(messageID) }),
           let message = known.messages.first(where: { $0.id == messageID }) {
            try await commitAgentHub()
            let sessionID = resolveCurrentSessionId(known.sessionId)
            await showAgentMessage(message, sessionID: sessionID, projectID: agentID)
            return sessionID
        }
        // Before downloading: a retry of a message already read needs no file.
        if let summary = agentConversationSummary(agent) {
            await hydrateSessionIfNeeded(summary: summary, project: agentConversationProject(agent))
            let id = resolveCurrentSessionId(summary.id)
            if stateForSession(id).messages.contains(where: { $0.id == messageID }) { return id }
        }
        let files = try await attachments()
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let prompt = buildPromptWithAttachments(trimmed, attachments: files)
        guard !prompt.isEmpty else { throw AgentHubError.emptyMessage }
        try await ensureAgentWorkingDirectory(agent)

        guard let agent = agentProfile(id: agentID), !agentsBeingDeleted.contains(agentID) else { throw AgentHubError.unknownAgent }
        let sessionID = agentConversationSummary(agent).map { resolveCurrentSessionId($0.id) } ?? openAgentConversationThread(agent, messageID: messageID)
        let message = AgentMessageBatch.Message(
            id: messageID, prompt: prompt, text: displayText ?? trimmed, attachments: files, receivedAt: receivedAt,
            referencedProjectIDs: referencedProjectIDs
        )
        if let index = agentMessageBatches.lastIndex(where: { $0.agentId == agentID && !$0.isClosed }) {
            // At or after the cutoff the message starts the next batch.
            if !agentMessageBatches[index].append(message) {
                closeAgentBatch(agentMessageBatches[index].id)
                agentMessageBatches.append(AgentMessageBatch(agentId: agentID, sessionId: sessionID, first: message))
            }
        } else {
            agentMessageBatches.append(AgentMessageBatch(agentId: agentID, sessionId: sessionID, first: message))
        }
        // On disk before it is shown, so what the user sees is never lost.
        try await commitAgentHub()
        await showAgentMessage(message, sessionID: resolveCurrentSessionId(sessionID), projectID: agentID)
        return resolveCurrentSessionId(sessionID)
    }

    /// The agent's first conversation, created before any provider has named it
    /// so that the first messages have somewhere to appear.
    private func openAgentConversationThread(_ agent: AgentProfile, messageID: UUID) -> String {
        let config = resolvedAgentConfig(agent)
        let provider = config.provider ?? selectedAgentProvider
        let model = config.model ?? fallbackModel(for: provider, project: agentConversationProject(agent))
        let id = "pending-agent-\(messageID.uuidString)"
        let session = ChatSession(
            id: id, projectId: agent.id, title: ChatSession.defaultTitle, agentProvider: provider, model: model,
            effort: config.effort, permissionMode: .auto, origin: .legacyRxCode
        )
        allSessionSummaries.insert(session.summary, at: 0)
        threadStore.upsert(session.summary)
        publishThreadCreated(session.summary)
        updateState(id) { state in
            state.agentProvider = provider
            state.model = model
            state.setEffort(config.effort)
            state.permissionMode = .auto
            if provider == .acp { state.acpClientId = acpSelectionParts(for: model)?.clientId }
        }
        registerAgentSession(id, projectId: agent.id)
        if let index = agentProfiles.firstIndex(where: { $0.id == agent.id }) { agentProfiles[index].primarySessionId = id }
        // Windows showing the empty conversation follow it.
        for window in registeredWindows() where window.selectedProject?.id == agent.id && window.currentSessionId == nil {
            window.currentSessionId = id
        }
        return id
    }

    /// Adds the message below everything already there, unread. A reply in
    /// progress continues in a new bubble after it.
    private func showAgentMessage(_ message: AgentMessageBatch.Message, sessionID: String, projectID: UUID) async {
        guard !stateForSession(sessionID).messages.contains(where: { $0.id == message.id }) else { return }
        let isFirst = !stateForSession(sessionID).messages.contains { $0.role == .user }
        keepOwnTranscript(sessionID)
        flushPendingUpdates(for: sessionID, forceText: true)
        updateState(sessionID) { state in
            if state.isStreaming {
                if state.messages.last?.role == .assistant, state.messages.last?.isStreaming == true {
                    state.messages[state.messages.count - 1].isStreaming = false
                }
                state.needsNewMessage = true
            }
            var shown = ChatMessage(id: message.id, role: .user, content: message.text, attachments: message.attachments.map(Attachment.init(dto:)), referencedProjectIDs: message.referencedProjectIDs)
            shown.agentHasRead = false
            state.messages.append(shown)
        }
        if isFirst {
            updateMobilePlaceholderTitleIfNeeded(sessionID: sessionID, firstUserMessage: message.text)
            if !stateForSession(sessionID).titleGenerationTriggered {
                updateState(sessionID) { $0.titleGenerationTriggered = true }
                Task { [weak self] in await self?.maybeGenerateLLMTitle(for: sessionID) }
            }
        }
        await saveSession(sessionId: sessionID, projectId: projectID, messages: stateForSession(sessionID).messages)
    }

    /// Claude's own log would show a batch as one message and drop unread ones,
    /// so RxCode's transcript is the record of an agent conversation.
    private func keepOwnTranscript(_ sessionID: String) {
        guard let index = allSessionSummaries.firstIndex(where: { $0.id == sessionID }),
              allSessionSummaries[index].origin == .cliBacked else { return }
        allSessionSummaries[index].origin = .legacyRxCode
        threadStore.upsert(allSessionSummaries[index])
    }

    // MARK: Cutoff

    private func scheduleAgentBatchCutoff(_ agentID: UUID) {
        agentIntakeTimers.removeValue(forKey: agentID)?()
        guard let batch = agentMessageBatches.first(where: { $0.agentId == agentID && !$0.isClosed }) else { return }
        // A message that arrived in time but is still downloading belongs to the batch.
        if agentIntakeArrivals[agentID]?.values.contains(where: { $0 < batch.cutoff }) == true { return }
        let wait = max(0, batch.cutoff.timeIntervalSince(agentIntakeNow()))
        agentIntakeTimers[agentID] = agentIntakeClock.schedule(at: agentIntakeClock.now + .seconds(wait)) { [weak self] in
            self?.agentIntakeTimers[agentID] = nil
            self?.closeAgentBatch(batch.id)
        }
    }

    private func closeAgentBatch(_ id: UUID) {
        guard let index = agentMessageBatches.firstIndex(where: { $0.id == id }), !agentMessageBatches[index].isClosed else { return }
        agentMessageBatches[index].isClosed = true
        persistAgentHub(immediately: true)
        let agentID = agentMessageBatches[index].agentId
        Task { await deliverAgentBatches(agentID) }
    }

    // MARK: Delivery

    /// Reserve the next turn while a chat batch is forming, being saved, or
    /// waiting for a live turn that declined steering. The report queue can
    /// otherwise start another turn before agentTurnEnded retries the batch.
    func hasPendingAgentChat(in sessionID: String) -> Bool {
        agentMessageBatches.contains { resolveCurrentSessionId($0.sessionId) == sessionID }
    }

    /// Gives every closed batch to the agent as one request: into its running turn
    /// when that takes live input, else as its next turn. A running turn is never
    /// interrupted for it.
    func deliverAgentBatches(_ agentID: UUID) async {
        guard agentBatchDeliveries.insert(agentID).inserted else { return }
        defer { agentBatchDeliveries.remove(agentID) }
        while let batch = mergeWaitingBatches(agentID) {
            let sessionID = resolveCurrentSessionId(batch.sessionId)
            guard let agent = agentProfile(id: agentID),
                  let summary = allSessionSummaries.first(where: { $0.id == sessionID }) else {
                return removeAgentBatch(batch.id)
            }
            let state = stateForSession(sessionID)
            if state.queueDispatchInProgress { return retryAgentBatches(agentID) }
            setAgentBatch(batch.id, dispatched: true)
            let revision = agentHubSaveRevision
            await agentHubPersistenceTask?.value
            guard agentHubSavedRevision >= revision else {
                setAgentBatch(batch.id, dispatched: false)
                return retryAgentBatches(agentID, after: .seconds(2))
            }
            if state.isStreaming {
                guard await steerAgentBatch(batch, sessionID: sessionID, agent: agent, summary: summary) else {
                    // Held: the end of the running turn delivers it.
                    setAgentBatch(batch.id, dispatched: false)
                    if stateForSession(resolveCurrentSessionId(sessionID)).isStreaming { return }
                    continue
                }
                removeAgentBatch(batch.id)
                continue
            }
            // Saving let another turn begin, such as a helper's report.
            if stateForSession(sessionID).isStreaming || stateForSession(sessionID).queueDispatchInProgress {
                setAgentBatch(batch.id, dispatched: false)
                return retryAgentBatches(agentID)
            }
            do {
                let result = try await sendCrossProject(
                    projectId: agentID, threadId: sessionID, prompt: agentBatchPrompt(batch),
                    streamID: batch.id, readMessageIDs: batch.messages.map(\.id),
                    waitForResponse: false, referencedProjectIDs: batch.referencedProjectIDs
                )
                if let error = result.error { throw AgentHubError.sendFailed(error) }
            } catch {
                logger.error("[Agents] could not deliver messages to agent=\(agentID.uuidString, privacy: .public): \(error.localizedDescription, privacy: .public)")
                updateState(sessionID) { $0.messages.append(ChatMessage(role: .assistant, content: error.localizedDescription, isError: true)) }
                removeAgentBatch(batch.id)
                await flushNextQueuedMessageIfNeeded(sessionID: sessionID)
            }
            return
        }
    }

    /// Everything closed and not sent yet, as one batch.
    private func mergeWaitingBatches(_ agentID: UUID) -> AgentMessageBatch? {
        let waiting = agentMessageBatches.filter { $0.agentId == agentID && $0.isClosed && !$0.isDispatched }
        guard var merged = waiting.first else { return nil }
        guard waiting.count > 1 else { return merged }
        for later in waiting.dropFirst() { merged.absorb(later) }
        let ids = Set(waiting.map(\.id))
        agentMessageBatches.removeAll { ids.contains($0.id) }
        agentMessageBatches.insert(merged, at: 0)
        return merged
    }

    private func retryAgentBatches(_ agentID: UUID, after delay: Duration = .milliseconds(200)) {
        Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            await self?.deliverAgentBatches(agentID)
        }
    }

    private func steerAgentBatch(_ batch: AgentMessageBatch, sessionID: String, agent: AgentProfile, summary: ChatSession.Summary) async -> Bool {
        guard let turnID = stateForSession(sessionID).activeStreamId, !agentFallbackTurns.contains(turnID) else { return false }
        let provider = stateForSession(sessionID).agentProvider ?? summary.agentProvider
        let projectNote = Self.projectMentionContext(for: batch.referencedProjectIDs, projects: projects)
        let prompt = agentBatchPrompt(batch)
        let steerPrompt = projectNote.isEmpty ? prompt : prompt + "\n\n" + projectNote
        let pending = SessionStreamState.PendingSteer(id: batch.id, prompt: steerPrompt, messageIDs: batch.messages.map(\.id))
        if provider == .claudeCode {
            updateState(sessionID) { $0.pendingSteers.append(pending) }
        }
        if let acpService = backend(for: provider, streamID: turnID) as? ACPService {
            let outcome = await acpService.steer(streamId: turnID, prompt: steerPrompt, message: nil)
            guard outcome != .declined else { return false }
            agentReportTurns.remove(turnID)
            if outcome == .injected {
                let key = resolveCurrentSessionId(sessionID)
                let ids = Set(pending.messageIDs)
                updateState(key) { state in
                    for index in state.messages.indices where ids.contains(state.messages[index].id) {
                        state.messages[index].markAgentRead()
                    }
                }
                if stateForSession(key).activeStreamId != turnID {
                    await saveSession(sessionId: key, projectId: agent.id, messages: stateForSession(key).messages)
                }
            }
            return true
        }
        guard await backend(for: provider, streamID: turnID).steer(streamId: turnID, prompt: steerPrompt) else {
            updateState(resolveCurrentSessionId(sessionID)) { $0.pendingSteers.removeAll { $0 === pending } }
            return false
        }
        // The user is part of this turn now, so its reply is theirs.
        agentReportTurns.remove(turnID)
        if provider == .codex {
            // Codex confirms the exact request before steer returns success.
            let key = resolveCurrentSessionId(sessionID)
            let ids = Set(pending.messageIDs)
            updateState(key) { state in
                for index in state.messages.indices where ids.contains(state.messages[index].id) {
                    state.messages[index].markAgentRead()
                }
            }
            if stateForSession(key).activeStreamId != turnID {
                await saveSession(sessionId: key, projectId: agent.id, messages: stateForSession(key).messages)
            }
        }
        return true
    }

    /// Gives the model the exact transcript quote, even when the visible message differs from its prompt.
    private func agentBatchPrompt(_ batch: AgentMessageBatch) -> String {
        guard let message = batch.messages.last,
              AgentMessageMarkup.parseTapback(message.text) == nil else { return batch.prompt }
        let displayed = ChatSession.extractDisplayedContent(from: message.text)
        let text = AgentMessageMarkup.parseReply(displayed.text).text
        let quote = AgentMessageMarkup.quote(text)
        guard !quote.isEmpty else { return batch.prompt }
        let example = AgentMessageMarkup.tapback(.like, on: quote)
        return "[RxCode tapback target for the latest user message: “\(quote)”. To react, call \(AgentMessagingTool.Kind.tapback.rawValue) with this exact text as message. Without that tool, use this markup and choose the reaction verb: \(example)]\n\n" + batch.prompt
    }

    private func setAgentBatch(_ id: UUID, dispatched: Bool) {
        guard let index = agentMessageBatches.firstIndex(where: { $0.id == id }) else { return }
        agentMessageBatches[index].isDispatched = dispatched
        persistAgentHub(immediately: true)
    }

    func removeAgentBatch(_ id: UUID) {
        guard agentMessageBatches.contains(where: { $0.id == id }) else { return }
        agentMessageBatches.removeAll { $0.id == id }
        persistAgentHub(immediately: true)
    }

    // MARK: Turn events

    /// The provider took a turn's prompt. Messages and assignments behind it are
    /// not sent again after this.
    func agentTurnAccepted(_ turnID: UUID) {
        removeAgentBatch(turnID)
        assignmentTurnAccepted(turnID)
        retryChatDuringReport(turnID)
    }

    /// A chat that arrived during startup may have tried to steer before the
    /// provider had a live turn. Give it another chance as soon as input is safe.
    func retryChatDuringReport(_ turnID: UUID) {
        guard agentReportTurns.contains(turnID), !agentFallbackTurns.contains(turnID),
              let batch = agentMessageBatches.first(where: {
                  $0.isClosed && !$0.isDispatched &&
                  sessionStates[resolveCurrentSessionId($0.sessionId)]?.activeStreamId == turnID
              }) else { return }
        Task { await deliverAgentBatches(batch.agentId) }
    }

    /// A turn is over, with everything RxCode does after one.
    func agentTurnEnded(_ turnID: UUID, sessionKey: String) {
        // A turn that failed before reading shows its error; the user sends again.
        removeAgentBatch(turnID)
        settleReportTurn(turnID, sessionKey: sessionKey)
        agentReportTurns.remove(turnID)
        agentContactedTurns.remove(turnID)
        assignmentTurnEnded(turnID)
        if let owner = agentContext(forSession: sessionKey), owner.role == .conversation {
            Task { await deliverAgentBatches(owner.agent.id) }
        }
    }

    /// After launch: shows messages the conversation wasn't saved with, and sends
    /// what the agent hadn't read. A batch handed over right before the quit counts
    /// as read only if the conversation says so.
    func recoverAgentMessages() async {
        for batch in agentMessageBatches {
            let sessionID = resolveCurrentSessionId(batch.sessionId)
            guard let agent = agentProfile(id: batch.agentId),
                  let summary = allSessionSummaries.first(where: { $0.id == sessionID }) else {
                removeAgentBatch(batch.id)
                continue
            }
            await hydrateSessionIfNeeded(summary: summary, project: agentConversationProject(agent))
            for message in batch.messages { await showAgentMessage(message, sessionID: sessionID, projectID: agent.id) }
            let ids = Set(batch.messages.map(\.id))
            if batch.isDispatched, stateForSession(sessionID).messages.contains(where: { ids.contains($0.id) && $0.agentHasRead == true }) {
                removeAgentBatch(batch.id)
                continue
            }
            setAgentBatch(batch.id, dispatched: false)
            if batch.isClosed { Task { await deliverAgentBatches(agent.id) } } else { scheduleAgentBatchCutoff(agent.id) }
        }
    }
}
