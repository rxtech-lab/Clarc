import Foundation
import os
import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI

extension AppState {
    // MARK: - Marketplace

    func loadMarketplace(forceRefresh: Bool = false) async {
        let revision = marketplaceStateRevision
        let marketplace = marketplace
        marketplaceLoading = true
        marketplaceSourceError = nil
        defer {
            if revision == marketplaceStateRevision {
                marketplaceLoading = false
            }
        }

        async let catalog = marketplace.fetchCatalog(forceRefresh: forceRefresh)
        async let installed = marketplace.installedPluginNames()

        let fetchedCatalog = await catalog
        let installedNames = await installed
        await marketplace.importInstalledPlugins(catalog: fetchedCatalog, installedNames: installedNames)

        let customSources = await marketplace.customSources()
        guard revision == marketplaceStateRevision else { return }
        marketplaceCatalog = fetchedCatalog
        marketplaceInstalledNames = installedNames
        marketplaceCustomSources = customSources
    }

    func installMarketplacePlugin(_ plugin: MarketplacePlugin) async {
        marketplacePluginStates[plugin.id] = .installing
        do {
            try await marketplace.installPlugin(plugin)
            marketplacePluginStates[plugin.id] = .installed
            marketplaceInstalledNames.insert(plugin.name)
        } catch {
            marketplacePluginStates[plugin.id] = .failed(error.localizedDescription)
            logger.error("Failed to install plugin \(plugin.name): \(error.localizedDescription)")
        }
    }

    func uninstallMarketplacePlugin(_ plugin: MarketplacePlugin) async {
        do {
            try await marketplace.uninstallPlugin(plugin)
            marketplaceInstalledNames.remove(plugin.name)
            marketplacePluginStates[plugin.id] = .notInstalled
        } catch {
            logger.error("Failed to uninstall plugin \(plugin.name): \(error.localizedDescription)")
        }
    }

    @discardableResult
    func addMarketplaceGitSource(url: String, ref: String?) async -> Bool {
        marketplaceSourceError = nil
        do {
            _ = try await marketplace.addCustomGitSource(url: url, ref: ref)
            marketplaceCustomSources = await marketplace.customSources()
            await loadMarketplace(forceRefresh: true)
            return true
        } catch {
            marketplaceSourceError = error.localizedDescription
            logger.error("Failed to add marketplace Git source: \(error.localizedDescription)")
            return false
        }
    }

    @discardableResult
    func removeMarketplaceGitSource(_ source: MarketplaceCustomSource) async -> Bool {
        marketplaceSourceError = nil
        do {
            try await marketplace.removeCustomGitSource(source)
            marketplaceCustomSources = await marketplace.customSources()
            await loadMarketplace(forceRefresh: true)
            return true
        } catch {
            marketplaceSourceError = error.localizedDescription
            logger.error("Failed to remove marketplace Git source: \(error.localizedDescription)")
            return false
        }
    }

    // MARK: - Attachment Management

    func addAttachment(_ attachment: Attachment, in window: WindowState) {
        window.attachments.append(attachment)
    }

    func removeAttachment(_ id: UUID, in window: WindowState) {
        window.removeAttachment(id)
    }

    func buildPromptWithAttachments(_ text: String, attachments: [Attachment]) -> String {
        guard !attachments.isEmpty else { return text }
        let attachmentLines = attachments.map(\.promptContext).joined(separator: "\n")
        let userText = text.isEmpty ? "See attached files" : text
        return "\(attachmentLines)\n\n\(userText)"
    }

    // MARK: - Private Helpers

    /// Use the latest conversation activity, including a user turn awaiting a reply.
    func lastResponseDate(from messages: [ChatMessage]) -> Date {
        messages.last(where: { $0.role == .user || $0.role == .assistant })?.timestamp
            ?? Date()
    }

    func cleanLoadedMessages(_ raw: [ChatMessage]) -> [ChatMessage] {
        raw.compactMap { message in
            var msg = message
            msg.isStreaming = false
            if msg.blocks.isEmpty, msg.agentPhoto == nil, msg.role == .assistant { return nil }
            return msg
        }
    }


    /// Build the routing summary for `persistence.loadFullSession`. Falls back
    /// to a synthesized `.cliBacked` summary when the session hasn't been
    /// indexed yet (e.g. brand-new session whose `.result` arrived before the
    /// summary list refresh).
    func summaryFor(sessionId: String, projectId: UUID) -> ChatSession.Summary {
        let fallbackProvider = defaultModelSelection(for: projects.first { $0.id == projectId }).provider
        return allSessionSummaries.first(where: { $0.id == sessionId })
            ?? ChatSession.Summary(
                id: sessionId, projectId: projectId, title: "",
                createdAt: Date(), updatedAt: Date(), isPinned: false,
                agentProvider: sessionStates[sessionId]?.agentProvider ?? fallbackProvider,
                origin: (sessionStates[sessionId]?.agentProvider ?? fallbackProvider).defaultSessionOrigin
            )
    }

    func hydrateSessionIfNeeded(summary: ChatSession.Summary, project: Project) async {
        if sessionStates[summary.id]?.messages.isEmpty != false,
           sessionStates[summary.id]?.isStreaming != true,
           let full = await persistence.loadFullSession(summary: summary, cwd: summary.worktreePath ?? project.path) {
            updateState(summary.id) { state in
                // A window or another sender can load this thread while disk I/O is pending.
                guard state.messages.isEmpty, !state.isStreaming else { return }
                state.messages = cleanLoadedMessages(full.messages)
            }
            restoreLegacyTurnOutcome(full.messages, sessionID: summary.id)
        }

        updateState(summary.id) { state in
            if state.agentProvider == nil { state.agentProvider = summary.agentProvider }
            if state.model == nil { state.model = summary.model }
            state.effort = state.effort(fallingBackTo: summary.effort)
            if state.permissionMode == nil { state.permissionMode = summary.permissionMode }
            if state.worktreePath == nil { state.worktreePath = summary.worktreePath }
            if state.worktreeBranch == nil { state.worktreeBranch = summary.worktreeBranch }
        }
    }

    /// Reload messages from the CLI's jsonl on disk and fill any blocks the
    /// live stream may have missed (e.g. ownership-transfer races, observation
    /// re-subscribe gaps). Fired off as a detached task so the stream loop is
    /// not delayed by the mmap parse.
    ///
    /// Replacement is gated on disk having strictly more block content than
    /// memory, so the common no-drift case produces no UI churn. Before the
    /// parse, the file size is compared against the last seen size — if the
    /// jsonl hasn't grown, the parse is skipped entirely.
    func reconcileFromDisk(sessionId: String, projectId: UUID, cwd: String) {
        let summary = summaryFor(sessionId: sessionId, projectId: projectId)
        let lastSize = lastReconciledJsonlSize[sessionId]

        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }

            let url = await self.cliStore.resolveExistingJsonlURL(sid: sessionId, cwd: cwd, recheckMissing: true)
            let currentSize = url.flatMap { url in
                ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.uint64Value
            }
            if let lastSize, let currentSize, currentSize <= lastSize { return }

            guard let full = await self.persistence.loadFullSession(summary: summary, cwd: cwd) else { return }
            let cleaned = await self.cleanLoadedMessages(full.messages)
            await MainActor.run {
                guard var state = self.sessionStates[sessionId], !state.isStreaming else { return }
                if let currentSize { self.lastReconciledJsonlSize[sessionId] = currentSize }
                let memBlocks = state.messages.reduce(0) { $0 + $1.blocks.count }
                let diskBlocks = cleaned.reduce(0) { $0 + $1.blocks.count }
                guard diskBlocks > memBlocks else { return }
                self.logger.info("[Reconcile] sid=\(sessionId, privacy: .public) memBlocks=\(memBlocks) diskBlocks=\(diskBlocks) — applied")
                state.messages = self.messagesWithPersistedHookCard(cleaned, sessionId: sessionId)
                self.sessionStates[sessionId] = state
            }
        }
    }

    /// Load messages in the background and inject without blocking the main thread.
    /// Does not overwrite if currently streaming or if messages already exist.
    /// `cwd` is needed so we can route to the CLI's jsonl when origin is `.cliBacked`.
    func loadMessagesInBackground(projectId: UUID, sessionId: String, cwd: String) {
        // Snapshot the summary while we're on MainActor so the detached task
        // can route by origin without awaiting back to us first.
        let summary = summaryFor(sessionId: sessionId, projectId: projectId)
        logger.info("[LoadMessages] start sid=\(sessionId, privacy: .public) origin=\(String(describing: summary.origin), privacy: .public) cwd=\(cwd, privacy: .public)")

        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            let full = await self.persistence.loadFullSession(summary: summary, cwd: summary.worktreePath ?? cwd)
            let cleaned: [ChatMessage]
            if let full {
                cleaned = await self.cleanLoadedMessages(full.messages)
            } else {
                cleaned = []
            }
            await MainActor.run {
                let rawCount = full?.messages.count ?? -1
                self.logger.info("[LoadMessages] loaded sid=\(sessionId, privacy: .public) rawMessages=\(rawCount) cleaned=\(cleaned.count)")
                guard var state = self.sessionStates[sessionId] else {
                    self.logger.error("[LoadMessages] dropped — no sessionState sid=\(sessionId, privacy: .public)")
                    return
                }
                // Always clear the loading flag, even if we bail out — otherwise the UI
                // would stay faded out forever on the failure / skip paths.
                state.isLoadingFromDisk = false
                defer { self.sessionStates[sessionId] = state }
                guard let full else {
                    self.logger.error("[LoadMessages] no session returned by persistence sid=\(sessionId, privacy: .public) origin=\(String(describing: summary.origin), privacy: .public)")
                    return
                }
                guard !state.isStreaming, state.messages.isEmpty else {
                    self.logger.info("[LoadMessages] skipped apply sid=\(sessionId, privacy: .public) isStreaming=\(state.isStreaming) existingMessages=\(state.messages.count)")
                    return
                }
                state.messages = self.messagesWithPersistedHookCard(cleaned, sessionId: sessionId)
                self.restoreLegacyTurnOutcome(full.messages, sessionID: sessionId)
                state.planDecisionSummaries = self.threadStore.loadPlanDecisions(sessionId: sessionId)
                if state.model == nil { state.model = full.model }
                state.effort = state.effort(fallingBackTo: full.effort)
                if state.permissionMode == nil { state.permissionMode = full.permissionMode }
                self.logger.info("[LoadMessages] applied sid=\(sessionId, privacy: .public) messages=\(state.messages.count) planDecisions=\(state.planDecisionSummaries.count)")
            }
        }
    }

    func saveCurrentSession(in window: WindowState) async {
        guard let project = window.selectedProject,
              let sessionId = window.currentSessionId else { return }
        await saveSession(
            sessionId: sessionId,
            projectId: project.id,
            messages: stateForSession(sessionId).messages
        )
    }

    func saveSession(sessionId: String, projectId: UUID, messages: [ChatMessage]) async {
        guard !messages.isEmpty else { return }

        // Preserve the existing title (which may have been renamed by the user or
        // generated by the LLM). Fall back to the default placeholder; the LLM
        // title generator replaces it once the first assistant reply arrives.
        let summary = allSessionSummaries.first(where: { $0.id == sessionId })
        let title: String
        if let existing = summary, !existing.title.isEmpty {
            title = existing.title
        } else {
            title = ChatSession.defaultTitle
        }

        let sessionModel = sessionStates[sessionId]?.model
            ?? summary?.model
        let sessionAgentProvider = sessionStates[sessionId]?.agentProvider
            ?? summary?.agentProvider
            ?? selectedAgentProvider
        let sessionEffort = if let state = sessionStates[sessionId] {
            state.effort(fallingBackTo: summary?.effort)
        } else {
            summary?.effort
        }
        let sessionPermissionMode = sessionStates[sessionId]?.permissionMode
            ?? summary?.permissionMode
        var origin = summary?.origin
            ?? sessionAgentProvider.defaultSessionOrigin
        // A thread that started under Claude (`.cliBacked`, where the CLI's jsonl
        // owns the message log and RxCode persists no messages of its own) but is
        // now running a different provider must migrate to RxCode's own message
        // store — otherwise the non-Claude turns are never persisted and vanish on
        // reload. The full in-memory history (including the Claude-era turns, which
        // are loaded before a switch) is written here under the new origin,
        // preserving continuity. Guarded so a mid-load race can't lock in a
        // truncated history.
        let isLoadingFromDisk = sessionStates[sessionId]?.isLoadingFromDisk ?? false
        if origin == .cliBacked, sessionAgentProvider != .claudeCode, !isLoadingFromDisk {
            origin = .legacyRxCode
        }
        let turnID = sessionStates[sessionId]?.latestTurnID
        let savingFinalTranscript = turnID != nil && sessionStates[sessionId]?.isStreaming == false
        let session = ChatSession(
            id: sessionId,
            projectId: projectId,
            title: title,
            messages: messages,
            createdAt: summary?.createdAt ?? messages[0].timestamp,
            updatedAt: lastResponseDate(from: messages),
            isPinned: summary?.isPinned ?? false,
            agentProvider: sessionAgentProvider,
            model: sessionModel,
            effort: sessionEffort,
            permissionMode: sessionPermissionMode,
            origin: origin,
            worktreePath: summary?.worktreePath,
            worktreeBranch: summary?.worktreeBranch,
            isArchived: summary?.isArchived ?? false,
            archivedAt: summary?.archivedAt,
            // Preserve review-thread linkage. Without this, re-saving a finished
            // `[Code Review]` child wipes its `parentThreadId`, un-nesting it from
            // the parent and making the sidebar disclosure control disappear.
            parentThreadId: summary?.parentThreadId,
            threadLabel: summary?.threadLabel,
            benchmarkID: summary?.benchmarkID,
            skipHooks: summary?.skipHooks ?? false
        )

        do {
            try await persistence.saveSession(session)
        } catch {
            logger.error("Failed to save session \(sessionId): \(error.localizedDescription)")
            return
        }

        // Update allSessionSummaries — skipped while streaming (updated only once after completion)
        guard sessionStates[sessionId]?.latestTurnID == turnID else { return }
        let isCurrentlyStreaming = sessionStates[sessionId]?.isStreaming ?? false
        if !isCurrentlyStreaming {
            var summary = session.summary
            summary.permissionMode = sessionStates[sessionId]?.permissionMode ?? summary.permissionMode
            let current = allSessionSummaries.first(where: { $0.id == sessionId })
            summary.hasUnfinishedTurn = current?.hasUnfinishedTurn
            // A transcript save can finish after the user removed a checkout.
            if let current, current.benchmarkID != nil {
                summary.worktreePath = current.worktreePath
                summary.worktreeBranch = current.worktreeBranch
            }
            withAnimation(nil) {
                while allSessionSummaries.filter({ $0.id == sessionId }).count > 1,
                      let lastIdx = allSessionSummaries.lastIndex(where: { $0.id == sessionId })
                {
                    allSessionSummaries.remove(at: lastIdx)
                }
                if let index = allSessionSummaries.firstIndex(where: { $0.id == sessionId }) {
                    allSessionSummaries[index] = summary
                } else {
                    allSessionSummaries.insert(summary, at: 0)
                }
            }
            threadStore.upsert(summary, finalTranscriptSaved: savingFinalTranscript)
            if savingFinalTranscript { sessionStates[sessionId]?.latestTurnID = nil }

            // Update the on-device semantic index. Skipped while streaming so
            // we only embed a thread once it has settled.
            let snapshot = session
            Task.detached(priority: .utility) { [searchService] in
                await searchService.indexThread(snapshot)
            }
        }

        // Update the project's lastSessionId
        if let index = projects.firstIndex(where: { $0.id == projectId }) {
            projects[index].lastSessionId = sessionId
            do {
                try await persistence.saveProjects(projects)
            } catch {
                logger.error("Failed to save projects: \(error.localizedDescription)")
            }
        }
    }

    func saveDraft(in window: WindowState) {
        let key = draftKey(for: window)
        let trimmed = window.inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { window.draftTexts.removeValue(forKey: key) }
        else { window.draftTexts[key] = window.inputText }
    }

    func saveQueue(in window: WindowState) {
        let key = queueKey(for: window)
        if window.messageQueue.isEmpty { window.draftQueues.removeValue(forKey: key) }
        else { window.draftQueues[key] = window.messageQueue }
    }

    /// Persistence key used for both the in-memory `draftQueues` mirror and the
    /// SwiftData `QueuedMessageRecord.sessionKey` column.
    func queueKey(for window: WindowState) -> String {
        draftKey(for: window)
    }

    func draftKey(for window: WindowState) -> String {
        window.currentSessionId ?? newDraftKey(for: window)
    }

    func newDraftKey(for window: WindowState) -> String {
        guard let projectId = window.selectedProject?.id else { return "new" }
        return "new:\(projectId.uuidString)"
    }

    func renameDraftState(from oldKey: String, to newKey: String, in window: WindowState) {
        guard oldKey != newKey else { return }

        if let text = window.draftTexts.removeValue(forKey: oldKey),
           window.draftTexts[newKey] == nil {
            window.draftTexts[newKey] = text
        }

        guard let queue = window.draftQueues.removeValue(forKey: oldKey) else { return }
        if var existing = window.draftQueues[newKey] {
            existing.append(contentsOf: queue)
            window.draftQueues[newKey] = existing
        } else {
            window.draftQueues[newKey] = queue
        }
    }

    // MARK: - Message Queue (persisted)

    func enqueueMessage(text: String, attachments: [Attachment], in window: WindowState) {
        let message = QueuedMessage(text: text, attachments: attachments)
        window.messageQueue.append(message)
        let key = queueKey(for: window)
        window.draftQueues[key] = window.messageQueue
        threadStore.appendQueued(sessionKey: key, message: message)
        broadcastMobileSessionStatus(sessionID: key)
    }

    func removeQueuedMessage(id: UUID, in window: WindowState) {
        guard !stateForSession(queueKey(for: window)).queueDispatchInProgress else { return }
        window.dequeueMessage(id: id)
        saveQueue(in: window)
        threadStore.removeQueued(id: id)
        queuedAssignmentRemoved(id)
        broadcastMobileSessionStatus(sessionID: queueKey(for: window))
    }

    /// Pops the head of the queue (the auto-flush path used when a stream ends)
    /// and removes the persisted row.
    func dequeueNextForFlush(in window: WindowState) -> QueuedMessage? {
        guard let next = window.dequeueNext() else { return nil }
        saveQueue(in: window)
        threadStore.removeQueued(id: next.id)
        broadcastMobileSessionStatus(sessionID: queueKey(for: window))
        return next
    }

    /// Interrupts the running turn and sends a chosen queued message as a new one.
    ///
    /// The blunt option, and the destructive one: whatever the agent had in
    /// flight is thrown away. `steerQueuedMessage(id:in:)` is the alternative
    /// that keeps the turn alive, so this runs only when the user asks for it
    /// by name — or when the agent can't be steered at all.
    func sendQueuedNow(id: UUID, in window: WindowState) async {
        guard let target = window.messageQueue.first(where: { $0.id == id }), !target.requiresSeparateTurn else { return }
        let state = streamState(in: window)
        guard !state.queueDispatchInProgress else { return }
        if (state.agentProvider ?? effectiveModelSelection(in: window).provider) == .acp {
            _ = await interruptACPAndSend([target], in: window)
            return
        }

        // Take a snapshot of remaining queue items so we can restore them after
        // `cancelStreaming` clobbers `window.inputText`/`window.attachments`.
        let remaining = window.messageQueue.filter { $0.id != id }
        let draftText = window.inputText
        let draftAttachments = window.attachments
        let shouldRestoreDraft = !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !draftAttachments.isEmpty

        // Clear the queue from memory + disk first, so the cancellation path
        // doesn't see the queued item we're about to send.
        let key = queueKey(for: window)
        window.messageQueue.removeAll()
        window.draftQueues.removeValue(forKey: key)
        threadStore.clearQueue(sessionKey: key)

        if isStreaming(in: window) {
            // Sending a queued message interrupts the current stream and starts
            // a new turn — not a session stop, so skip the stop hooks.
            await cancelStreaming(in: window, fireStopHooks: false)
        }

        // Restore the remaining items into memory + disk.
        for msg in remaining {
            window.messageQueue.append(msg)
            threadStore.appendQueued(sessionKey: key, message: msg)
        }
        if remaining.isEmpty {
            window.draftQueues.removeValue(forKey: key)
        } else {
            window.draftQueues[key] = window.messageQueue
        }

        window.inputText = target.text
        window.attachments = target.attachments
        await send(in: window)
        if shouldRestoreDraft {
            window.inputText = draftText
            window.attachments = draftAttachments
        }
        broadcastMobileSessionStatus(sessionID: key)
    }

    /// Concatenates every queued message (texts joined with a blank line,
    /// attachments merged in order), cancels any in-flight stream, clears the
    /// queue, then sends the combined message as a single user turn.
    ///
    /// The interrupting counterpart to `steerAllQueuedAsOne(in:)`, chosen the
    /// same way: only when the user asks for it by name.
    func sendAllQueuedAsOne(in window: WindowState) async {
        // Assigned work stays queued as a turn of its own.
        let snapshot = window.messageQueue.filter { !$0.requiresSeparateTurn }
        let reserved = window.messageQueue.filter(\.requiresSeparateTurn)
        guard !snapshot.isEmpty else { return }
        let state = streamState(in: window)
        guard !state.queueDispatchInProgress else { return }
        if (state.agentProvider ?? effectiveModelSelection(in: window).provider) == .acp {
            _ = await interruptACPAndSend(snapshot, in: window)
            return
        }

        let draftText = window.inputText
        let draftAttachments = window.attachments
        let shouldRestoreDraft = !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !draftAttachments.isEmpty

        let key = queueKey(for: window)
        window.messageQueue.removeAll()
        window.draftQueues.removeValue(forKey: key)
        threadStore.clearQueue(sessionKey: key)

        if isStreaming(in: window) {
            // Sending the combined queue interrupts the current stream and
            // starts a new turn — not a session stop, so skip the stop hooks.
            await cancelStreaming(in: window, fireStopHooks: false)
        }

        for message in reserved {
            window.messageQueue.append(message)
            threadStore.appendQueued(sessionKey: key, message: message)
        }
        if !reserved.isEmpty { window.draftQueues[key] = reserved }

        let combinedText = combinedQueuedText(snapshot)
        let combinedAttachments = snapshot.flatMap(\.attachments)

        window.inputText = combinedText
        window.attachments = combinedAttachments
        await send(in: window)
        if shouldRestoreDraft {
            window.inputText = draftText
            window.attachments = draftAttachments
        }
        broadcastMobileSessionStatus(sessionID: key)
    }

    /// Keep the selected rows available until the agent has closed its old
    /// prompt and RxCode has started the replacement in the same thread.
    func interruptACPAndSend(_ messages: [QueuedMessage], in window: WindowState) async -> Bool {
        guard let sessionID = window.currentSessionId, let project = window.selectedProject,
              !messages.isEmpty, beginQueueDispatch(sessionID: sessionID, requiresActiveTurn: false) else { return false }
        defer { endQueueDispatch(sessionID: sessionID) }

        let state = stateForSession(sessionID)
        let ready: Bool
        if state.isStreaming {
            ready = await cancelStreaming(in: window, fireStopHooks: false, waitForACPResponse: true)
        } else if let service = backend(for: .acp) as? ACPService {
            ready = await service.prepareQueuedFollowUp(
                cancelling: nil, sessionKey: sessionID,
                requiresSession: state.providerSessionIds[AgentProvider.acp.rawValue] != nil
            )
        } else {
            ready = true
        }
        guard ready else {
            if window.currentSessionId == resolveCurrentSessionId(sessionID) {
                window.errorMessage = "The ACP client didn’t confirm that the response ended. Your instruction is still queued."
                window.showError = true
            }
            return false
        }
        let key = resolveCurrentSessionId(sessionID)
        let current = stateForSession(key)
        guard !current.isStreaming, current.agentProvider == state.agentProvider,
              current.acpClientId == state.acpClientId else { return false }
        let sender: WindowState
        if window.currentSessionId == key, window.selectedProject?.id == project.id {
            sender = window
        } else {
            sender = WindowState()
            sender.currentSessionId = key
            sender.selectedProject = project
        }
        let text = combinedQueuedText(messages)
        let (attachments, temporaryPaths) = AttachmentFactory.resolvingClipboardImages(messages.flatMap(\.attachments))
        let prompt = buildPromptWithAttachments(text, attachments: attachments)
        guard await sendPrompt(prompt, displayText: text, attachments: attachments,
                               tempFilePaths: temporaryPaths, in: sender) != nil else { return false }
        removeDispatchedMessages(messages, sessionID: key, sourceWindow: window)
        return true
    }

    /// Sends the next queued message for a background session (one the window is not currently displaying).
    /// Foreground session queues are handled by InputBarView via the isStreaming onChange handler.
    func processBackgroundQueue(
        for sessionKey: String,
        projectId: UUID,
        cwd: String,
        in window: WindowState
    ) async {
        guard sessionStates[sessionKey]?.isStreaming != true,
              sessionStates[sessionKey]?.queueDispatchInProgress != true else { return }
        guard var queue = window.draftQueues[sessionKey], let head = queue.first else { return }
        // Assignments and agent reports are tied to the turn that handles them.
        guard !head.requiresSeparateTurn else {
            return await flushNextQueuedMessageIfNeeded(sessionID: sessionKey)
        }
        let next = queue.removeFirst()
        if queue.isEmpty { window.draftQueues.removeValue(forKey: sessionKey) }
        else { window.draftQueues[sessionKey] = queue }
        threadStore.removeQueued(id: next.id)

        let (resolvedAttachments, tempFilePaths) = AttachmentFactory.resolvingClipboardImages(next.attachments)
        let prompt = buildPromptWithAttachments(next.text, attachments: resolvedAttachments)
        let displayText = next.text
        let streamId = UUID()
        let projectSelection = defaultModelSelection(for: projects.first { $0.id == projectId })
        let agentProvider = sessionStates[sessionKey]?.agentProvider ?? projectSelection.provider
        let history = agentProvider == .flowcy ? sessionStates[sessionKey]?.messages ?? [] : []

        updateState(sessionKey) { state in
            state.messages.append(ChatMessage(role: .user, content: displayText, attachments: resolvedAttachments))
            state.inFlightUserAttachments = resolvedAttachments
            state.isStreaming = true
            state.hasUncheckedCompletion = false
            state.activeStreamId = streamId
            state.streamingStartDate = Date()
            state.currentTurnOutputTokensByMessage.removeAll(keepingCapacity: true)
            state.currentTurnOutputTokensUnkeyed = 0
        }
        resumeTaskForStreamingSession(sessionKey)
        await beginTurnRecovery(sessionID: sessionKey, streamID: streamId)

        let currentPermissionMode = sessionStates[sessionKey]?.permissionMode ?? permissionMode
        let model = sessionStates[sessionKey]?.model ?? projectSelection.model
        let effort = sessionStates[sessionKey]?.effort ?? (selectedEffort == "auto" ? nil : selectedEffort)
        var hookSettingsPath: String?
        if agentProvider == .claudeCode, !currentPermissionMode.skipsHookPipeline {
            do { hookSettingsPath = try await permission.writeHookSettingsFile() }
            catch { logger.error("Failed to write hook settings for background queue: \(error.localizedDescription)") }
        }

        await permission.registerSession(sid: sessionKey, projectKey: cwd, mode: currentPermissionMode)

        let acpSelection = agentProvider == .acp ? acpSelectionParts(for: model) : nil
        await CodingAnalyticsRecorder.shared.begin(
            threadID: sessionKey, projectID: projectId, turnID: streamId, prompt: displayText,
            provider: agentProvider,
            clientID: agentProvider == .acp
                ? (acpSelection?.clientId ?? sessionStates[sessionKey]?.acpClientId ?? selectedACPClientId) : nil,
            model: acpSelection?.model ?? model,
            usageLimits: codingAnalyticsLimits(provider: agentProvider, model: model,
                clientID: acpSelection?.clientId ?? sessionStates[sessionKey]?.acpClientId, phase: .start)
        )
        let task = Task { [weak self, window] in
            guard let self else { return }
            await self.processStream(
                streamId: streamId,
                prompt: prompt,
                cwd: cwd,
                cliSessionId: sessionKey,
                internalSessionKey: sessionKey,
                agentProvider: agentProvider,
                model: model,
                effort: effort,
                hookSettingsPath: hookSettingsPath,
                permissionMode: currentPermissionMode,
                projectId: projectId,
                history: history,
                window: window
            )
            for path in tempFilePaths {
                try? FileManager.default.removeItem(atPath: path)
            }
        }
        sessionStates[sessionKey]?.streamTask = task
    }

    func handleError(_ error: Error, in window: WindowState) {
        logger.error("AppState error: \(error.localizedDescription)")
        addErrorMessage(error.localizedDescription, in: window)
    }

    func addErrorMessage(_ text: String, in window: WindowState) {
        let key = window.currentSessionId ?? window.newSessionKey
        let msg = ChatMessage(role: .assistant, content: text, isError: true)
        updateState(key) { $0.messages.append(msg) }
    }

    // MARK: - Claude Settings Reader

    nonisolated static func readPermissionModeFromSettings() -> PermissionMode {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/settings.json")
        if let data = try? Data(contentsOf: url),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let permissions = json["permissions"] as? [String: Any],
           let mode = permissions["defaultMode"] as? String,
           let parsed = PermissionMode(rawValue: mode)
        {
            return parsed
        }
        if let saved = UserDefaults.standard.string(forKey: "selectedPermissionMode"),
           let parsed = PermissionMode(rawValue: saved)
        {
            return parsed
        }
        return .auto
    }
}
