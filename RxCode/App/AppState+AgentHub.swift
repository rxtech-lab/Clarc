import Foundation
import os
import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI

// MARK: - Agents: storage, projects and conversations

extension AppState {
    /// The workspace's agent store, created on first use.
    var agentHubStore: AgentHubStore {
        if let store = agentHubStoreInstance { return store }
        let store = AgentHubStore(rootURL: activeWorkspace.storageURL.appendingPathComponent("agents", isDirectory: true))
        agentHubStoreInstance = store
        return store
    }

    func loadAgentHubFromDisk() async {
        let contents = await agentHubStore.load()
        agentProfiles = contents.agents
        agentMemoryNotes = contents.memory
        agentJobs = contents.jobs
        agentRemoteAccess = contents.remoteAccess
        agentMessageBatches = contents.messages
        agentHubLoaded = true
        if !agentHooksWithdrawnBeforeLoad.isEmpty {
            for index in agentProfiles.indices {
                agentProfiles[index].hookSubscriptions.removeAll(where: agentHooksWithdrawnBeforeLoad.contains)
            }
            agentHooksWithdrawnBeforeLoad = []
            persistAgentHub(immediately: true)
        }
        screenShareService.apply(agentRemoteAccess)
        scheduleAgentHubBroadcast()
        // Jobs cut off by the last quit are already marked. Outcomes it recorded
        // but didn't hand over are reported now.
        Task { await reconcileAgentJobReports() }
    }

    /// Saves everything after a short delay so bursts of edits write once,
    /// and tells paired phones. `immediately` skips the delay for changes a
    /// quit must not lose.
    func persistAgentHub(immediately: Bool = false) {
        guard agentHubLoaded else { return }
        let previous = agentHubPersistenceTask
        previous?.cancel()
        agentHubSaveRevision += 1
        let revision = agentHubSaveRevision
        agentHubPersistenceTask = Task { [weak self] in
            // Saves run one after another, so an older one can't land last.
            await previous?.value
            if !immediately {
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled else { return }
            }
            guard let self else { return }
            let contents = AgentHubStore.Contents(
                agents: agentProfiles, memory: agentMemoryNotes, jobs: agentJobs, remoteAccess: agentRemoteAccess,
                messages: agentMessageBatches
            )
            do { try await agentHubStore.save(contents) } catch { return }
            agentHubSavedRevision = max(agentHubSavedRevision, revision)
        }
        scheduleAgentHubBroadcast()
    }

    var agentHubHasUnsavedChanges: Bool { agentHubSavedRevision < agentHubSaveRevision }

    /// Writes pending changes before the app quits.
    func flushAgentHub() async {
        guard agentHubHasUnsavedChanges else { return }
        persistAgentHub(immediately: true)
        await agentHubPersistenceTask?.value
    }

    // MARK: Lookup

    func agentProfile(id: UUID) -> AgentProfile? {
        agentProfiles.first { $0.id == id }
    }

    /// The agent whose conversation or subagent project is `projectId`.
    func agentOwning(projectId: UUID) -> (agent: AgentProfile, role: AgentPromptBuilder.Role)? {
        for agent in agentProfiles {
            if agent.id == projectId { return (agent, .conversation) }
            if agent.subagentProjectId == projectId { return (agent, .subagent) }
        }
        return nil
    }

    func isAgentProject(_ projectId: UUID) -> Bool {
        agentOwning(projectId: projectId) != nil
    }

    /// The route a chat in `project` belongs on.
    func chatRoute(for project: Project?) -> GeneralRoute? {
        guard let project else { return nil }
        if project.isGlobalChat || isAgentProject(project.id) { return .agents }
        return nil
    }

    /// Folder the agent's turns and shell tasks run in.
    func agentWorkingDirectory(_ agent: AgentProfile) -> String {
        if let path = agent.workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty {
            return (path as NSString).expandingTildeInPath
        }
        return agentHubStore.homeURL(for: agent.id).path
    }

    func agentConversationProject(_ agent: AgentProfile) -> Project {
        Project(id: agent.id, name: agent.displayName, path: agentWorkingDirectory(agent))
    }

    func agentSubagentProject(_ agent: AgentProfile) -> Project {
        Project(
            id: agent.subagentProjectId,
            name: String(localized: "\(agent.displayName) · Subagents"),
            path: agentWorkingDirectory(agent)
        )
    }

    /// The conversation or subagent project with `id`, if an agent owns it.
    func agentVirtualProject(id: UUID) -> Project? {
        guard let owner = agentOwning(projectId: id) else { return nil }
        return owner.role == .conversation ? agentConversationProject(owner.agent) : agentSubagentProject(owner.agent)
    }

    var agentVirtualProjects: [Project] {
        agentProfiles.flatMap { [agentConversationProject($0), agentSubagentProject($0)] }
    }

    /// The model every turn of `agent` uses: its own, else the default task agent.
    func resolvedAgentConfig(_ agent: AgentProfile) -> TaskAgentConfig {
        agent.agent.isAssigned ? agent.agent : defaultTaskAgent()
    }

    // MARK: Conversations

    /// The agent's conversation threads, newest first.
    func agentConversationSummaries(_ agent: AgentProfile) -> [ChatSession.Summary] {
        allSessionSummaries
            .filter {
                $0.projectId == agent.id && !$0.isArchived && $0.threadLabel != AgentJob.collaborationThreadLabel
            }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    /// The app owns the visible conversation. Provider transcripts may still be
    /// used to resume the agent, so record deletions alongside the chat history.
    @discardableResult
    func deleteAgentConversationMessage(_ deletion: AgentMessageDeletion, in requestedID: String) async throws -> String {
        let sessionID = resolveCurrentSessionId(requestedID)
        let unavailable = AgentHubError.sendFailed(String(localized: "This message is unavailable."))
        guard let summary = allSessionSummaries.first(where: { $0.id == sessionID }),
              let owner = agentOwning(projectId: summary.projectId), owner.role == .conversation,
              summary.threadLabel != AgentJob.subagentThreadLabel else { throw unavailable }
        var message = sessionStates[sessionID]?.messages.first { $0.id == deletion.messageID }
        if message == nil || summary.origin == .cliBacked {
            let project = agentConversationProject(owner.agent)
            let saved = await persistence.loadFullSession(summary: summary, cwd: summary.worktreePath ?? project.path)
            guard resolveCurrentSessionId(sessionID) == sessionID else { throw unavailable }
            let live = sessionStates[sessionID]
            message = live?.messages.first { $0.id == deletion.messageID }
                ?? saved?.messages.first { $0.id == deletion.messageID }
            // Older Claude conversations must keep the IDs currently in the
            // transcript. The CLI parser recreates IDs on every load.
            if summary.origin == .cliBacked {
                guard var saved, let message, !message.isStreaming, live?.isStreaming != true else { throw unavailable }
                if let live, !live.messages.isEmpty { saved.messages = live.messages }
                saved.origin = .legacyRxCode
                try await persistence.saveSession(saved)
                guard let index = allSessionSummaries.firstIndex(where: { $0.id == sessionID }) else { throw unavailable }
                allSessionSummaries[index].origin = .legacyRxCode
                threadStore.upsert(allSessionSummaries[index])
            }
        }
        guard let message, !message.isStreaming, message.role == .user || message.role == .assistant else { throw unavailable }
        try threadStore.deleteAgentBubble(deletion, sessionID: sessionID)
        if mobileFullMessageCache?.sessionID == sessionID { mobileFullMessageCache = nil }
        if sessionStates[sessionID]?.messages.contains(where: { $0.id == deletion.messageID }) == true {
            updateState(sessionID) { state in
                if let index = state.messages.firstIndex(where: { $0.id == deletion.messageID }) {
                    state.messages[index].mergeAgentBubbleDeletions([deletion.key])
                }
            }
        } else {
            var updated = message
            updated.mergeAgentBubbleDeletions([deletion.key])
            broadcastMobileMessageDiff(sessionKey: sessionID, prev: [message], next: [updated], isStreaming: false)
        }
        return sessionID
    }

    /// The agent's one ongoing conversation, which the Agents tab, the phone,
    /// job reports and teammates all continue: the most recent thread. Agents
    /// made before conversations became continuous may have older threads too.
    func agentConversationSummary(_ agent: AgentProfile) -> ChatSession.Summary? {
        agentConversationSummaries(agent).first
    }

    /// Threads from before the conversation became continuous, newest first.
    func agentEarlierConversations(_ agent: AgentProfile) -> [ChatSession.Summary] {
        Array(agentConversationSummaries(agent).dropFirst())
    }

    /// Threads of the agent's subagents and scheduled runs, newest first.
    func agentSubagentSummaries(_ agent: AgentProfile) -> [ChatSession.Summary] {
        allSessionSummaries
            .filter { $0.projectId == agent.subagentProjectId }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    /// Shows the agent's ongoing conversation in `window`, or an empty
    /// composer set to the agent's model before the first message.
    func openAgentConversation(_ agentId: UUID, in window: WindowState) {
        guard let agent = agentProfile(id: agentId) else { return }
        let project = agentConversationProject(agent)
        if window.selectedProject?.id != project.id {
            window.cancelSessionSwitchTask()
            selectProject(project, in: window)
        }
        window.generalRoute = .agents
        if let summary = agentConversationSummary(agent) {
            if window.currentSessionId != summary.id {
                selectSession(id: summary.id, in: window)
            }
            if agent.primarySessionId != summary.id, let index = agentProfiles.firstIndex(where: { $0.id == agentId }) {
                agentProfiles[index].primarySessionId = summary.id
                persistAgentHub()
            }
        } else {
            // A teammate reply thread may be showing; the conversation starts fresh.
            if window.currentSessionId != nil { beginNewChat(in: window) }
            applyAgentModel(agent, to: window)
        }
        window.generalRoute = .agents
        window.requestInputFocus = true
    }

    /// Opens one of the agent's threads (conversation or subagent) in `window`.
    func openAgentThread(_ sessionId: String, in window: WindowState) {
        selectSession(id: sessionId, in: window)
    }

    func applyAgentModel(_ agent: AgentProfile, to window: WindowState) {
        applyAgentConversationSettings(agent, to: window)
        if let effort = resolvedAgentConfig(agent).effort, !effort.isEmpty { window.sessionEffort = effort }
    }

    /// Applies the profile even when a conversation was restored with older session overrides.
    func applyAgentConversationSettings(_ agent: AgentProfile, to window: WindowState) {
        let config = resolvedAgentConfig(agent)
        let provider = config.provider ?? selectedAgentProvider
        let model = config.model ?? fallbackModel(for: provider, project: agentConversationProject(agent))
        window.sessionAgentProvider = provider
        window.sessionModel = model
        window.sessionPermissionMode = .auto
        let clientID = provider == .acp ? acpSelectionParts(for: model)?.clientId : nil
        updateState(window.currentSessionId ?? window.newSessionKey) { state in
            if state.agentProvider != provider || state.model != model { state.activeModelName = nil }
            state.agentProvider = provider
            state.model = model
            state.acpClientId = clientID
            state.permissionMode = .auto
        }
    }

    /// Sends the agent a message from the user. Returns the conversation, which
    /// shows it at once; the agent reads it after a short pause.
    @discardableResult
    func sendMessageToAgent(
        _ agentId: UUID,
        text: String,
        displayText: String? = nil,
        attachments: [Attachment] = [],
        messageID: UUID = UUID(),
        referencedProjectIDs: [UUID]? = nil
    ) async throws -> String {
        try await receiveAgentMessage(
            agentId, text: text, displayText: displayText, messageID: messageID,
            referencedProjectIDs: referencedProjectIDs
        ) { attachments }
    }

    func ensureAgentWorkingDirectory(_ agent: AgentProfile) async throws {
        let path = agentWorkingDirectory(agent)
        try await Task.detached(priority: .userInitiated) {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        }.value
    }

    // MARK: CRUD

    /// Adds `agent`, or replaces the stored agent with the same id.
    @discardableResult
    func upsertAgent(_ agent: AgentProfile) -> AgentProfile {
        var agent = agent
        agent.name = agent.name.trimmingCharacters(in: .whitespacesAndNewlines)
        agent.updatedAt = .now
        if let index = agentProfiles.firstIndex(where: { $0.id == agent.id }) {
            let modelChanged = agentProfiles[index].agent != agent.agent
            // The conversation link is owned by the Mac, not by edits from a form.
            agent.lastMessageClearID = agentProfiles[index].lastMessageClearID
            agent.phoneMessages = agentProfiles[index].phoneMessages
            // Likewise, only the agent chooses which hooks it follows.
            agent.hookSubscriptions = agentProfiles[index].hookSubscriptions
            agent.primarySessionId = agentProfiles[index].primarySessionId
            agent.subagentProjectId = agentProfiles[index].subagentProjectId
            agent.createdAt = agentProfiles[index].createdAt
            agentProfiles[index] = agent
            if modelChanged { applyAgentModelToConversation(agent) }
        } else {
            agent.hookSubscriptions = []
            agentProfiles.append(agent)
        }
        persistAgentHub()
        return agent
    }

    /// Moves the ongoing conversation onto the agent's (new) model, so an edit
    /// takes effect on the next message instead of only in new threads. A
    /// provider change starts a fresh model session, which gets the recent
    /// messages replayed (see `agentContinuity`).
    func applyAgentModelToConversation(_ agent: AgentProfile) {
        guard let summary = agentConversationSummary(agent) else { return }
        let sessionId = resolveCurrentSessionId(summary.id)
        let config = resolvedAgentConfig(agent)
        guard let provider = config.provider else { return }
        let model = config.model ?? fallbackModel(for: provider, project: agentConversationProject(agent))
        let acpClientId = provider == .acp ? acpSelectionParts(for: model)?.clientId : nil
        updateState(sessionId) { state in
            state.agentProvider = provider
            state.model = model
            if let effort = config.effort { state.setEffort(effort) }
            state.acpClientId = acpClientId
            state.activeModelName = nil
        }
        for window in registeredWindows() where window.currentSessionId == sessionId {
            window.sessionAgentProvider = provider
            window.sessionModel = model
            if let effort = config.effort { window.sessionEffort = effort }
        }
    }

    func clearAgentMessages(_ id: UUID, requestID: UUID = UUID(), previousClearID: UUID?) async throws {
        guard let agent = agentProfile(id: id) else { throw AgentHubError.unknownAgent }
        if agent.lastMessageClearID == requestID {
            try await commitAgentHub()
            return
        }
        guard agent.lastMessageClearID == previousClearID else {
            throw AgentHubError.sendFailed(String(localized: "The conversation has changed. Reopen it and try again."))
        }
        guard agentsClearingMessages.insert(id).inserted else { throw AgentHubError.clearingMessages }
        defer { agentsClearingMessages.remove(id) }

        let conversations = allSessionSummaries.filter { $0.projectId == id && $0.threadLabel != AgentJob.collaborationThreadLabel }
        guard agentIntakeTail[id] == nil, !agentBatchDeliveries.contains(id),
              !agentMessageBatches.contains(where: { $0.agentId == id }),
              !conversations.contains(where: { sessionStates[$0.id]?.isStreaming == true || sessionStates[$0.id]?.queueDispatchInProgress == true }) else {
            throw AgentHubError.sendFailed(String(localized: "Wait for the agent to finish receiving or replying to messages, then try again."))
        }

        defer {
            scheduleMobileSnapshotBroadcast()
            scheduleAgentHubBroadcast()
        }
        for summary in conversations {
            try await persistence.deleteSession(projectId: id, sessionId: summary.id, origin: summary.origin,
                                                cwd: summary.worktreePath ?? agentWorkingDirectory(agent))
            for window in registeredWindows() where window.currentSessionId == summary.id {
                window.cancelSessionSwitchTask()
                resetToNewChat(in: window)
                applyAgentModel(agent, to: window)
                window.agentReplyQuote = nil
            }
            discardCodingPlanRun(threadID: summary.id)
            threadStore.delete(id: summary.id)
            allSessionSummaries.removeAll { $0.id == summary.id }
            sessionStates[summary.id] = nil
            agentSessionOwners[summary.id] = nil
            removeThreadFileEditsFromIndex([summary.id])
            await searchService.removeThread(id: summary.id)
        }
        guard let index = agentProfiles.firstIndex(where: { $0.id == id }) else { throw AgentHubError.unknownAgent }
        agentProfiles[index].primarySessionId = nil
        agentProfiles[index].phoneMessages.removeAll()
        agentProfiles[index].lastMessageClearID = requestID
        try await commitAgentHub()
    }

    /// Deletes the agent with its memory, schedules and job history. Its
    /// threads stay in history and search, like those of a removed project.
    func deleteAgent(id: UUID) async {
        guard agentProfile(id: id) != nil, agentsBeingDeleted.insert(id).inserted else { return }
        defer { agentsBeingDeleted.remove(id) }
        agentHookCenter.discardBatch(for: id)
        for job in agentJobs where (job.agentId == id || job.targetAgentId == id) && job.status.isActive {
            await cancelAgentJob(job.id, reason: "The agent was deleted.")
        }
        for task in scheduledTasks where task.agentId == id {
            deleteScheduledTask(id: task.id)
        }
        agentIntakeTimers.removeValue(forKey: id)?()
        agentMessageBatches.removeAll { $0.agentId == id }
        agentProfiles.removeAll { $0.id == id }
        agentMemoryNotes.removeAll { $0.agentId == id }
        agentJobs.removeAll { $0.agentId == id }
        agentComputerUseActivity.removeValue(forKey: id)
        agentHookSubscriptionTokens = agentHookSubscriptionTokens.filter { $0.key.agentID != id }
        persistAgentHub()
        await agentHubStore.removeFolder(for: id)
    }

    func agentSchedules(_ agentId: UUID) -> [ScheduledTask] {
        scheduledTasks.filter { $0.agentId == agentId && $0.assignmentId == nil }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    // MARK: Memory

    func agentMemory(_ agentId: UUID) -> [AgentMemoryNote] {
        agentMemoryNotes.filter { $0.agentId == agentId }.sorted { $0.updatedAt > $1.updatedAt }
    }

    @discardableResult
    func addAgentMemory(
        agentId: UUID,
        content: String,
        kind: AgentMemoryNote.Kind,
        source: AgentMemoryNote.Source
    ) throws -> AgentMemoryNote {
        guard agentProfile(id: agentId) != nil else { throw AgentHubError.unknownAgent }
        let text = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw AgentHubError.emptyMemory }
        let note = AgentMemoryNote(agentId: agentId, content: text, kind: kind, source: source)
        agentMemoryNotes.insert(note, at: 0)
        agentMemoryNotes = AgentMemoryNote.pruned(agentMemoryNotes)
        persistAgentHub()
        return note
    }

    @discardableResult
    func updateAgentMemory(id: UUID, content: String, kind: AgentMemoryNote.Kind?) throws -> AgentMemoryNote {
        guard let index = agentMemoryNotes.firstIndex(where: { $0.id == id }) else { throw AgentHubError.unknownMemory }
        let text = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw AgentHubError.emptyMemory }
        agentMemoryNotes[index].content = String(text.prefix(AgentMemoryNote.contentLimit))
        if let kind { agentMemoryNotes[index].kind = kind }
        agentMemoryNotes[index].updatedAt = .now
        persistAgentHub()
        return agentMemoryNotes[index]
    }

    func deleteAgentMemory(id: UUID) {
        agentMemoryNotes.removeAll { $0.id == id }
        persistAgentHub()
    }

    // MARK: Remote access

    func setAgentRemoteAccess(_ policy: AgentRemoteAccessPolicy) {
        agentRemoteAccess = AgentRemoteAccessPolicy(allowsViewing: policy.allowsViewing, allowsControl: policy.allowsControl)
        persistAgentHub()
        screenShareService.apply(agentRemoteAccess)
    }

    // MARK: Turn context

    /// Remembers which agent project a session key belongs to, so IDE tool
    /// calls of a brand-new thread resolve before its summary exists.
    func registerAgentSession(_ sessionKey: String, projectId: UUID) {
        guard isAgentProject(projectId) else { return }
        agentSessionOwners[sessionKey] = projectId
    }

    /// The agent and role of the thread behind `sessionKey`.
    func agentContext(forSession sessionKey: String) -> (agent: AgentProfile, role: AgentPromptBuilder.Role)? {
        let resolved = resolveCurrentSessionId(sessionKey)
        if let assignment = activeAssignment(forSession: resolved), assignment.job.isAssignment,
           let agent = agentProfile(id: assignment.job.agentId) {
            return (agent, .subagent)
        }
        if let projectId = agentSessionOwners[sessionKey] ?? agentSessionOwners[resolved],
           let owner = agentOwning(projectId: projectId) {
            return owner
        }
        if let summary = allSessionSummaries.first(where: { $0.id == resolved || $0.id == sessionKey }) {
            return agentOwning(projectId: summary.projectId)
        }
        return nil
    }

    /// The provider and model a session runs with, for computer-use routing.
    func agentSessionModel(_ sessionKey: String, agent: AgentProfile) -> (provider: AgentProvider?, model: String?) {
        let resolved = resolveCurrentSessionId(sessionKey)
        let state = sessionStates[resolved] ?? sessionStates[sessionKey]
        let config = resolvedAgentConfig(agent)
        return (state?.agentProvider ?? config.provider, state?.model ?? config.model)
    }

    /// Background context for one turn in an agent project; empty otherwise.
    func agentPromptContext(
        projectId: UUID,
        sessionKey: String,
        provider: AgentProvider,
        model: String?,
        hasIDETools: Bool,
        resumesNativeSession: Bool = true,
        forVoiceCall: Bool = false
    ) -> String {
        guard let owner = agentOwning(projectId: projectId) else { return "" }
        registerAgentSession(sessionKey, projectId: projectId)
        let agent = owner.agent
        let schedules = agentSchedules(agent.id).map {
            AgentPromptBuilder.ScheduleLine(
                id: $0.id, name: $0.name,
                schedule: $0.dueAt.map { "once at \(ISO8601DateFormatter().string(from: $0))" } ?? "cron \($0.cronExpression)",
                isEnabled: $0.isEnabled, nextRun: $0.nextRunDate()
            )
        }
        // A resumed primary cannot see replies generated in another provider's session.
        let needsRecap = agent.fallbackModels?.isEmpty == false && providerSessionIdMap(for: sessionKey).count > 1
        let continuity = owner.role == .conversation
            ? agentContinuity(sessionKey: sessionKey, resumesNativeSession: resumesNativeSession && !needsRecap)
            : nil
        var context = AgentPromptBuilder.context(
            agent: agent,
            role: owner.role,
            memory: agentMemory(agent.id),
            jobs: agentJobs.filter { $0.projectGroupID == nil && $0.agentId == agent.id },
            schedules: schedules,
            teammates: agentTeammates(of: agent.id),
            continuity: continuity,
            provider: provider,
            model: model,
            hasIDETools: hasIDETools,
            hasPairedPhone: canDeliverAgentMessages,
            canCallPhone: hasIDETools && !voiceCallTools(forSession: sessionKey).isEmpty,
            toolRole: agentToolRole(forSession: sessionKey),
            // Teammate requests have no continuity and go to another agent.
            chatsWithUser: continuity != nil,
            forVoiceCall: forVoiceCall
        )
        // A schedule or a previous voice session may have made this call.
        // Its message is absent from the conversation's text history.
        if forVoiceCall, let target = DesktopThreadCall.shared.target(for: sessionKey, app: self),
           let reason = MobileSyncService.shared.voiceCalls.messageForAnsweredCall(target.conversation) {
            context = "You called the user and they answered. Convey this quoted message as background. Only act on new requests from the user.\n\(reason.debugDescription)\n\n" + context
        }
        return context
    }

    /// When the user last wrote in the thread and, for a turn that starts a
    /// fresh model session on an existing thread, the recent messages to
    /// replay. `nil` for teammate reply threads, which aren't the user's chat.
    func agentContinuity(sessionKey: String, resumesNativeSession: Bool) -> AgentPromptBuilder.Continuity? {
        let resolved = resolveCurrentSessionId(sessionKey)
        if allSessionSummaries.first(where: { $0.id == resolved || $0.id == sessionKey })?.threadLabel
            == AgentJob.collaborationThreadLabel {
            return nil
        }
        var messages = (sessionStates[resolved] ?? sessionStates[sessionKey])?.messages ?? []
        // This turn's own prompt is already in the transcript.
        if messages.last?.role == .user { messages.removeLast() }
        let previousUserMessageAt = messages.last { $0.role == .user }?.timestamp
        guard !resumesNativeSession else {
            return AgentPromptBuilder.Continuity(previousUserMessageAt: previousUserMessageAt, recap: [])
        }
        // Recap what the user saw: messaging calls, not the agent's private text.
        let recap = AgentConversationProjection.visibleMessages(Array(messages.suffix(120))).compactMap { message -> AgentPromptBuilder.Continuity.Line? in
            guard !message.isError else { return nil }
            let text = message.content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            return .init(fromUser: message.role == .user, text: text, timestamp: message.timestamp)
        }
        return AgentPromptBuilder.Continuity(previousUserMessageAt: previousUserMessageAt, recap: recap)
    }

    /// IDE tools an agent thread gets on top of the standard set.
    func agentHubTools(forSession sessionKey: String) -> [IDETool] {
        guard let owner = agentContext(forSession: sessionKey) else { return [] }
        let session = agentSessionModel(sessionKey, agent: owner.agent)
        let resolved = resolveCurrentSessionId(sessionKey)
        // A teammate's reply thread answers another agent, not the user.
        let chatsWithUser = allSessionSummaries.first(where: { $0.id == resolved || $0.id == sessionKey })?.threadLabel
            != AgentJob.collaborationThreadLabel
        return IDEToolRegistry.agentHubTools(
            isConversation: owner.role == .conversation,
            notifiesPhone: owner.agent.notifiesPhone,
            computerUse: owner.agent.computerUse.resolvedDriver(provider: session.provider, model: session.model),
            hasTeammates: agentProfiles.count > 1,
            canSendAttachments: agentRelaySessionID(for: sessionKey) != nil,
            role: agentToolRole(forSession: sessionKey),
            chatsWithUser: chatsWithUser
        )
    }

    // MARK: Notifications

    /// A tool or provider message boundary starts a new assistant segment.
    func finishAgentReplySegment(for sessionID: String) {
        guard let state = sessionStates[sessionID], state.streamingStartDate != nil,
              state.messages.last?.role == .assistant, state.messages.last?.isStreaming == true,
              state.messages.last?.blocks.contains(where: { $0.isText || $0.toolCall.map { AgentMessagingTool.kind(of: $0) != nil } == true }) == true,
              agentContext(forSession: sessionID)?.role == .conversation else { return }
        sessionStates[sessionID]?.needsNewMessage = true
    }

    func notifyCompletedAgentBubbles(
        sessionID: String, startedAt: Date, completedStreamID: UUID? = nil
    ) {
        let channels = notificationRouting[.agentResponseComplete]
        let postLocalBanner = !hookController.isAppActive
        guard channels.contains(.pairedDevices) || (postLocalBanner && channels.contains(.desktop)),
              let state = sessionStates[sessionID],
              let streamID = completedStreamID ?? state.activeStreamId,
              assignment(forTurn: streamID) == nil,
              let owner = agentContext(forSession: sessionID), owner.role == .conversation else { return }

        let messages = state.messages
        var replies: [(text: String, receipt: AssistantReplyReceipt, messageReceipt: AssistantReplyReceipt?)] = []
        let isBeingRead = isViewingChat(sessionID)
        for (messageID, texts) in ChatTranscriptListItem.completedAgentReplies(in: messages, since: startedAt) {
            let handled = state.handledAgentBubbles[messageID, default: 0]
            guard handled < texts.count else { continue }
            sessionStates[sessionID]?.handledAgentBubbles[messageID] = texts.count
            if !isBeingRead {
                let messageReceipt = messages.last { $0.id == messageID }.map {
                    AssistantReplyReceipt(messageID: messageID, text: $0.content)
                }
                replies.append(contentsOf: texts.enumerated().dropFirst(handled).map { index, text in
                    (text, AssistantReplyReceipt(messageID: messageID, text: text, bubbleIndex: index), messageReceipt)
                })
            }
        }
        guard !replies.isEmpty else { return }
        let id = resolveCurrentSessionId(sessionID)
        NotificationService.shared.postAgentReplies(
            from: owner.agent, replies: replies,
            sessionId: id, workspaceID: activeWorkspace.id,
            shouldDeliver: { [weak self] in self?.isViewingChat(id) == false }
        )
    }

    /// Whether an agent's message can reach the user right now: agent messages
    /// are routed to this Mac, or to paired devices and one is paired.
    var canDeliverAgentMessages: Bool {
        !NotificationService.shared.reachableChannels(for: .agentMessage).isEmpty
    }

    /// Records `message` in the agent's conversation and notifies the user on
    /// this Mac and/or paired devices (per the agent-message routing), opening
    /// the agent's conversation when tapped.
    func notifyPhone(fromAgent agent: AgentProfile, title: String?, message: String, sessionId: String?) {
        let trimmedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let payloadTitle = (trimmedTitle?.isEmpty == false ? trimmedTitle : nil) ?? agent.displayName
        let body = String(message.prefix(600))
        if let index = agentProfiles.firstIndex(where: { $0.id == agent.id }) {
            let notice = AgentProfile.PhoneMessage(body: body, sessionID: sessionId.map(resolveCurrentSessionId))
            agentProfiles[index].phoneMessages.insert(notice, at: 0)
            agentProfiles[index].phoneMessages = Array(agentProfiles[index].phoneMessages.prefix(50))
            persistAgentHub()
        }
        postAgentMessageNotification(
            title: String(payloadTitle.prefix(120)),
            body: body,
            projectId: agent.id,
            sessionId: sessionId.map(resolveCurrentSessionId),
            agent: agent
        )
    }

    /// Delivers an agent-sent message to the platforms chosen for agent messages.
    func postAgentMessageNotification(
        title: String, body: String, projectId: UUID?, sessionId: String?, agent: AgentProfile? = nil
    ) {
        Task {
            await NotificationService.shared.postAgentMessage(
                title: title, body: body, projectId: projectId, sessionId: sessionId,
                workspaceID: activeWorkspace.id, agent: agent
            )
        }
    }
}

enum AgentHubError: LocalizedError {
    case unknownAgent
    case unknownMemory
    case unknownJob
    case unknownSchedule
    case unknownProject
    case threadNotAssignable
    case clearingMessages
    case workerThreadDeleted
    case workerThreadArchived
    case workerProjectRemoved
    case mainAgentProvider(AgentProvider)
    case emptyMessage
    case emptyMemory
    case contactSelf
    case collaborationTooDeep
    case sendFailed(String)

    var errorDescription: String? {
        switch self {
        case .unknownAgent: String(localized: "This agent no longer exists.")
        case .unknownMemory: String(localized: "This memory note no longer exists.")
        case .unknownJob: String(localized: "This job no longer exists.")
        case .unknownSchedule: String(localized: "This schedule no longer exists.")
        case .unknownProject: String(localized: "This project no longer exists.")
        case .threadNotAssignable: String(localized: "Work can't be assigned to this thread. Choose a project thread or a new helper.")
        case .clearingMessages: String(localized: "Messages are being cleared. Try again in a moment.")
        case .workerThreadDeleted: String(localized: "The helper’s thread was deleted.")
        case .workerThreadArchived: String(localized: "The helper’s thread was archived.")
        case .workerProjectRemoved: String(localized: "The helper’s project was removed from RxCode.")
        case .mainAgentProvider(let provider):
            String(localized: "\(provider.displayNameText) can’t be limited to talking and assigning work, so it can’t run an agent’s conversation. Edit the agent and choose a Claude, Codex or local model. \(provider.displayNameText) can still run its helpers.")
        case .emptyMessage: String(localized: "Write a message first.")
        case .emptyMemory: String(localized: "A memory note can't be empty.")
        case .contactSelf: String(localized: "An agent can't send a request to itself.")
        case .collaborationTooDeep:
            String(localized: "This request is already \(AgentJob.maxCollaborationHops) hops deep between agents. Answer it yourself instead of passing it on.")
        case .sendFailed(let message): message
        }
    }
}
