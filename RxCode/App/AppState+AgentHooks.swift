import Foundation
import os
import RxCodeCore
import RxCodeSync

// MARK: - Agents: IDE events an agent chose to hear

extension AppState {
    /// Adds RxCode's own hooks to the catalog. Runs once per workspace.
    func registerBuiltInAgentHooks() {
        let petListener = PetCompanionHook()
        agentHookCenter.onOccurrence = { [weak self] event, completion in
            guard let self else { return }
            petListener.receive(event, completion: completion, controller: hookController,
                                notificationsEnabled: notificationsEnabled)
        }
        agentHookCenter.onBatchReady = { [weak self] agentID, events in
            Task { await self?.deliverAgentHookEvents(events, to: agentID) }
        }
        for definition in AgentHookDefinition.builtIn {
            do {
                _ = try registerAgentHook(definition)
            } catch {
                logger.error("[AgentHooks] \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    // MARK: Catalog

    /// Makes a hook available to agents. The returned id publishes its events
    /// and withdraws it. Agents that chose the name in an earlier launch
    /// follow the new registration.
    @discardableResult
    func registerAgentHook(_ definition: AgentHookDefinition) throws -> UUID {
        let id = try agentHookCenter.register(definition)
        refreshAgentHookCatalog()
        return id
    }

    /// Updates the list the Events screens show, here and on paired phones.
    private func refreshAgentHookCatalog() {
        let catalog = agentHookCenter.definitions.map {
            AgentHookInfo(name: $0.name, title: $0.title, summary: $0.summary.isEmpty ? $0.description : $0.summary,
                          systemImage: $0.systemImage)
        }
        guard catalog != agentHookCatalog else { return }
        agentHookCatalog = catalog
        scheduleAgentHubBroadcast()
    }

    /// Withdraws a hook for every agent: its id retires at once, every
    /// subscription to it ends, and its waiting events are dropped.
    func unregisterAgentHook(_ registrationID: UUID) {
        guard let definition = agentHookCenter.retire(registrationID) else { return }
        refreshAgentHookCatalog()
        agentHookSubscriptionTokens = agentHookSubscriptionTokens.filter { $0.key.registrationID != registrationID }
        if agentHubLoaded {
            for index in agentProfiles.indices {
                agentProfiles[index].hookSubscriptions.removeAll { $0 == definition.name }
            }
            persistAgentHub(immediately: true)
        } else {
            // Saved profiles are not in memory yet; applied when they load.
            agentHooksWithdrawnBeforeLoad.insert(definition.name)
        }
        settleDroppedAgentHookEvents(agentHookCenter.removeEvents(of: registrationID))
    }

    // MARK: Subscriptions

    func isAgent(_ agentID: UUID, subscribedTo name: String) -> Bool {
        agentProfile(id: agentID)?.hookSubscriptions.contains(name) == true
    }

    /// Starts delivering `name` to the agent, from the next event on.
    func subscribeAgent(_ agentID: UUID, to name: String) throws {
        guard agentHookCenter.registrationID(named: name) != nil else { throw AgentHookError.unknownHook(name) }
        guard let index = agentProfiles.firstIndex(where: { $0.id == agentID }) else { throw AgentHubError.unknownAgent }
        guard !agentProfiles[index].hookSubscriptions.contains(name) else { return }
        agentProfiles[index].hookSubscriptions.append(name)
        persistAgentHub(immediately: true)
    }

    /// Stops delivering `name` to the agent and drops what was waiting for it.
    func unsubscribeAgent(_ agentID: UUID, from name: String) {
        guard let index = agentProfiles.firstIndex(where: { $0.id == agentID }),
              agentProfiles[index].hookSubscriptions.contains(name) else { return }
        agentProfiles[index].hookSubscriptions.removeAll { $0 == name }
        persistAgentHub(immediately: true)
        guard let registrationID = agentHookCenter.registrationID(named: name) else { return }
        agentHookSubscriptionTokens[.init(agentID: agentID, registrationID: registrationID)] = nil
        settleDroppedAgentHookEvents(agentHookCenter.removeEvents(of: registrationID, for: agentID))
    }

    /// How many of the available events the agent follows.
    func followedEventCount(_ agentID: UUID) -> Int {
        agentHookCatalog.filter { isAgent(agentID, subscribedTo: $0.name) }.count
    }

    /// The user's switch on an Events screen, here or on a phone.
    func setAgent(_ agentID: UUID, follows name: String, _ enabled: Bool) throws {
        if enabled { try subscribeAgent(agentID, to: name) } else { unsubscribeAgent(agentID, from: name) }
    }

    /// Binds a saved subscription to the hook's active registration.
    private func agentHookToken(agentID: UUID, hook name: String, registrationID: UUID) -> UUID? {
        guard !agentsBeingDeleted.contains(agentID), isAgent(agentID, subscribedTo: name),
              agentHookCenter.registrationID(named: name) == registrationID else { return nil }
        let key = AgentHookSubscriptionKey(agentID: agentID, registrationID: registrationID)
        if let token = agentHookSubscriptionTokens[key] { return token }
        let token = UUID()
        agentHookSubscriptionTokens[key] = token
        return token
    }

    /// Whether the agent may hear about something in `projectID`: every project
    /// its IDE tools reach, and its own subagents. Its conversations are left
    /// out, since that is where events are delivered and one would cause the next.
    func agent(_ agentID: UUID, canHearProject projectID: UUID) -> Bool {
        projectID == Project.globalChatID
            || projects.contains { $0.id == projectID }
            || agentProfile(id: agentID)?.subagentProjectId == projectID
    }

    private func agent(_ agentID: UUID, canHear event: AgentHookEvent) -> Bool {
        if let job = event.job { return job.agentId == agentID }
        if event.hook == .approvalRequested || event.hook == .questionAsked {
            guard event.projectID != nil, event.threadID?.hasPrefix("pet-") != true else { return false }
        }
        if let threadID = event.threadID, threadIsHiddenFromAgentHooks(threadID) { return false }
        return event.projectID.map { agent(agentID, canHearProject: $0) } ?? true
    }

    // MARK: Publishing

    /// Records one occurrence for every agent that follows the hook and may
    /// hear about it. Returns those agents; empty for a repeated occurrence or
    /// a retired id.
    @discardableResult
    func publishAgentHook(
        _ registrationID: UUID,
        occurrenceID: String,
        fields: [String: String],
        projectID: UUID? = nil,
        threadID: String? = nil,
        job: AgentJob? = nil,
        completion: SessionEndPayload? = nil
    ) -> [UUID] {
        guard let hook = agentHookCenter.definition(for: registrationID),
              agentHookCenter.admit(occurrence: occurrenceID, registrationID: registrationID) else { return [] }
        var event = AgentHookEvent(
            occurrenceID: occurrenceID, registrationID: registrationID, hook: hook, occurredAt: .now,
            fields: fields, projectID: projectID, threadID: threadID, job: job
        )
        agentHookCenter.onOccurrence?(event, completion)
        var recipients: [UUID] = []
        for agentID in agentProfiles.map(\.id) {
            guard let token = agentHookToken(agentID: agentID, hook: hook.name, registrationID: registrationID),
                  agent(agentID, canHear: event) else { continue }
            event.subscriptionToken = token
            agentHookCenter.enqueue(event, for: agentID)
            recipients.append(agentID)
        }
        return recipients
    }

    /// Reports tasks that moved into Done between two states of one board.
    func publishTaskCompletions(from previous: TaskBoard?, to board: TaskBoard, projectID: UUID) {
        guard let previous, let hook = agentHookCenter.registrationID(named: AgentHookDefinition.taskCompleted.name) else { return }
        for (task, previousStatus) in board.completedTasks(since: previous) {
            publishAgentHook(hook, occurrenceID: UUID().uuidString, fields: [
                "task_id": task.id.uuidString,
                "title": task.title,
                "previous_status": previous.column(for: previousStatus).name,
                "status": board.column(for: task.status).name,
                "project_id": projectID.uuidString,
                "project_name": sessionProject(id: projectID)?.name ?? "",
            ], projectID: projectID)
        }
    }

    /// Reports a thread identity RxCode just created. Call it only where one is
    /// created, never where an existing thread is opened or renamed.
    func publishThreadCreated(_ summary: ChatSession.Summary) {
        publishThreadEvent(.threadCreated, occurrenceID: summary.id, threadID: summary.id,
                           title: summary.title, projectID: summary.projectId)
    }

    /// Reports a running turn that ended as `SessionEndReason.cancelled`.
    func publishThreadStopped(_ sessionKey: String, streamID: UUID, project: Project) {
        guard !sessionEndHooksSuppressed(sessionKey: sessionKey, sessionId: sessionKey) else { return }
        let id = resolveCurrentSessionId(sessionKey)
        publishThreadEvent(.threadStopped, occurrenceID: streamID.uuidString, threadID: sessionKey,
                           title: allSessionSummaries.first { $0.id == id }?.title ?? "", projectID: project.id)
    }

    private func publishThreadEvent(
        _ definition: AgentHookDefinition, occurrenceID: String, threadID: String, title: String, projectID: UUID
    ) {
        guard let hook = agentHookCenter.registrationID(named: definition.name),
              !threadIsHiddenFromAgentHooks(threadID) else { return }
        publishAgentHook(hook, occurrenceID: occurrenceID, fields: [
            "thread_id": threadID,
            "title": title,
            "project_id": projectID.uuidString,
            "project_name": sessionProject(id: projectID)?.name ?? "",
        ], projectID: projectID, threadID: threadID)
    }

    /// Whether the thread opts out of lifecycle hooks. A new thread's flag is
    /// saved only once its real id is known, so it is also tracked from creation.
    private func threadIsHiddenFromAgentHooks(_ threadID: String) -> Bool {
        let id = resolveCurrentSessionId(threadID)
        return hookController.threadSkipsHooks(sessionId: id)
            || threadsCreatedWithoutHooks.contains { resolveCurrentSessionId($0) == id }
    }

    /// Puts a job's outcome in its owner's batch. `false` when the owner doesn't
    /// follow job outcomes and the ordinary report applies.
    func publishJobOutcome(_ job: AgentJob) -> Bool {
        guard let hook = agentHookCenter.registrationID(named: AgentHookDefinition.jobFinished.name) else { return false }
        return publishAgentHook(hook, occurrenceID: job.id.uuidString, fields: [
            "job_id": job.id.uuidString, "status": job.status.rawValue, "report": job.completionDetails,
        ], job: job).contains(job.agentId)
    }

    // MARK: Delivery

    /// Sends a ready batch, one message per conversation.
    func deliverAgentHookEvents(_ events: [AgentHookEvent], to agentID: UUID) async {
        var order: [String] = []
        var groups: [String: [AgentHookEvent]] = [:]
        for event in events {
            let destination = agentNoticeDestination(agentID, preferred: event.job?.parentSessionId) ?? ""
            if groups[destination] == nil { order.append(destination) }
            groups[destination, default: []].append(event)
        }
        let deliveries = order.map { destination in
            let group = groups[destination] ?? []
            return Task { await deliverAgentHookGroup(group, to: agentID, destination: destination) }
        }
        for delivery in deliveries { await delivery.value }
    }

    private func deliverAgentHookGroup(_ events: [AgentHookEvent], to agentID: UUID, destination: String) async {
        await deliverAgentNotice(to: agentID, preferredSession: destination.isEmpty ? nil : destination) { [weak self] target in
            guard let self else { return nil }
            // Withdrawal, unsubscribing and access changes count until this moment.
            var kept: [AgentHookEvent] = []
            var dropped: [AgentHookEvent] = []
            for event in events {
                let token = agentHookToken(agentID: agentID, hook: event.hook.name, registrationID: event.registrationID)
                if token != event.subscriptionToken || !agent(agentID, canHear: event) {
                    dropped.append(event)
                } else if event.job.map({ claimAgentJobReport($0, destination: target) }) ?? true {
                    kept.append(event)
                }
            }
            settleDroppedAgentHookEvents(dropped)
            guard !kept.isEmpty else { return nil }
            return AgentNotice(
                text: agentHookMessage(kept),
                displayText: kept.count == 1
                    ? "↩︎ \(kept[0].hook.title)"
                    : String(localized: "↩︎ \(kept.count) events"),
                jobIDs: kept.compactMap(\.job?.id)
            )
        }
    }

    /// A job outcome that left the hook path still owes its owner the ordinary
    /// report; a cancellation stays silent.
    private func settleDroppedAgentHookEvents(_ events: [AgentHookEvent]) {
        for snapshot in events.compactMap(\.job) {
            let job = agentJob(id: snapshot.id) ?? snapshot
            guard !job.parentNotified else { continue }
            if job.status == .succeeded || job.status == .failed || job.status == .interrupted {
                updateAgentJob(job.id, immediately: true) { current in
                    if let index = current.reports.lastIndex(where: { $0.kind == .result || $0.kind == .failure }),
                       !current.reports[index].isReplySaved {
                        current.reports[index].isClosed = false
                        current.reports[index].isDelivered = false
                    }
                }
                Task { await reportAgentJob(job) }
            } else {
                markAgentJobsReported([job.id])
            }
        }
    }

    private func agentHookMessage(_ events: [AgentHookEvent]) -> String {
        let formatter = ISO8601DateFormatter()
        var lines = [events.count == 1
            ? "[RxCode event] Something you follow happened:"
            : "[RxCode events] \(events.count) things you follow happened, in this order:"]
        for (index, event) in events.enumerated() {
            lines.append("")
            lines.append("\(index + 1). \(event.hook.title) (\(event.hook.name)) at \(formatter.string(from: event.occurredAt))")
            if let sessionID = event.job?.sessionKey ?? event.threadID,
               let link = threadDeepLink(for: sessionID) {
                lines.append("thread_url: \(link.url.absoluteString)")
            }
            if let job = event.job {
                lines.append(job.completionDetails)
                continue
            }
            for field in event.hook.fields {
                guard var value = event.fields[field.name], !value.isEmpty else { continue }
                // A new thread's placeholder id may have been replaced since.
                if event.threadID == value { value = resolveCurrentSessionId(value) }
                lines.append("\(field.name): \(value.replacingOccurrences(of: "\n", with: " "))")
            }
        }
        lines.append("")
        lines.append(AgentPromptBuilder.eventReplyGuidance)
        return lines.joined(separator: "\n")
    }
}

struct AgentHookSubscriptionKey: Hashable {
    let agentID: UUID
    let registrationID: UUID
}

// MARK: - Messages RxCode writes to an agent

/// A message from RxCode to an agent: a job report, or events it follows.
struct AgentNotice {
    let text: String
    let displayText: String
    /// Jobs whose outcome the message reports.
    var jobIDs: [UUID] = []
    /// Also the id of the queued message and of the turn that reads it.
    var id = UUID()
    /// Deterministic assistant reply message ID so retries never duplicate visible replies.
    var replyMessageID: UUID? = nil
    /// Told once whether the conversation accepted or queued the message.
    var onFinished: ((Bool) -> Void)?
}

enum AgentNoticeDestinationResult: Equatable {
    case resolved(String)
    case createPrimary
    case deletedOrigin
    case unavailable
}

extension AppState {
    /// Resolves the target conversation for a notice on every attempt.
    /// When an explicit `preferred` originating thread was deleted, returns
    /// `.deletedOrigin` instead of silently leaking the reply into another chat.
    func resolveAgentNoticeDestination(_ agentID: UUID, preferred: String?) -> AgentNoticeDestinationResult {
        guard let agent = agentProfile(id: agentID), !agentsBeingDeleted.contains(agentID) else {
            return .unavailable
        }
        if let preferred {
            let id = resolveCurrentSessionId(preferred)
            if allSessionSummaries.contains(where: { $0.id == id && $0.projectId == agentID }) {
                return .resolved(id)
            }
            if sessionStates[id] != nil {
                return .resolved(id)
            }
            if let record = threadStore.fetch(id: id), record.projectId == agentID {
                return .resolved(id)
            }
            return .deletedOrigin
        }
        if let summary = agentConversationSummary(agent) {
            return .resolved(summary.id)
        }
        return .createPrimary
    }

    /// The conversation `preferred` when it still exists, else the agent's
    /// current one when no originating thread was specified. `nil` when the
    /// originating thread was deleted or before the agent's first conversation.
    func agentNoticeDestination(_ agentID: UUID, preferred: String?) -> String? {
        switch resolveAgentNoticeDestination(agentID, preferred: preferred) {
        case .resolved(let id): id
        case .createPrimary, .deletedOrigin, .unavailable: nil
        }
    }

    /// Sends a message to the agent, or queues it behind the running turn.
    ///
    /// `prepare` runs immediately before the handoff, with nothing suspended in
    /// between, and receives the conversation the message goes to. Returning
    /// `nil` cancels the delivery. `onDeletedOrigin` runs when an explicit
    /// `preferredSession` was deleted so the caller can close delivery cleanly.
    func deliverAgentNotice(
        to agentID: UUID,
        preferredSession: String?,
        onDeletedOrigin: (() -> Void)? = nil,
        prepare: (String?) -> AgentNotice?
    ) async {
        guard let agent = agentProfile(id: agentID), !agentsBeingDeleted.contains(agentID) else { return }
        var accepted = false
        var jobIDs: [UUID] = []
        var onFinished: ((Bool) -> Void)?
        defer {
            if !accepted { agentJobReportsInFlight.subtract(jobIDs) }
            onFinished?(accepted)
        }
        do {
            try await ensureAgentWorkingDirectory(agent)
            // Load the transcript first, so sending doesn't suspend between the
            // busy check and the start of the turn, where another turn could begin.
            func resolvedTarget() -> String?? {
                switch resolveAgentNoticeDestination(agentID, preferred: preferredSession) {
                case .resolved(let id): return .some(id)
                case .createPrimary: return .some(nil)
                case .deletedOrigin:
                    onDeletedOrigin?()
                    return nil
                case .unavailable:
                    return nil
                }
            }
            guard var target = resolvedTarget() else { return }
            while let id = target, sessionStates[id]?.isStreaming != true,
                  let summary = allSessionSummaries.first(where: { $0.id == id }) {
                await hydrateSessionIfNeeded(summary: summary, project: agentConversationProject(agent))
                guard let refreshed = resolvedTarget() else { return }
                target = refreshed
                if target == id { break }
            }
            guard let agent = agentProfile(id: agentID), !agentsBeingDeleted.contains(agentID),
                  let notice = prepare(target) else { return }
            jobIDs = notice.jobIDs
            onFinished = notice.onFinished

            if let target {
                let state = stateForSession(target)
                if state.isStreaming || state.queueDispatchInProgress || hasPendingAgentChat(in: target)
                    || !threadStore.loadQueue(sessionKey: target).isEmpty {
                    let queued = QueuedMessage(id: notice.id, text: notice.text, attachments: [], reportedJobIDs: notice.jobIDs)
                    threadStore.appendQueued(sessionKey: target, message: queued)
                    appendToWindowQueueMirrors(sessionID: target, message: queued)
                    broadcastMobileSessionStatus(sessionID: target)
                    accepted = true
                    markAgentJobsReported(jobIDs)
                    // Does nothing while a turn runs; its end flushes the queue.
                    await flushNextQueuedMessageIfNeeded(sessionID: target)
                    return
                }
            }
            let config = target == nil ? resolvedAgentConfig(agent) : TaskAgentConfig()
            agentReportTurns.insert(notice.id)
            let result = try await sendCrossProject(
                projectId: agentID, threadId: target, prompt: notice.text, displayText: notice.displayText, hidePrompt: true,
                messageID: notice.id, streamID: notice.id,
                agentProvider: config.provider, model: config.model, effort: config.effort,
                permissionMode: config.permissionMode, waitForResponse: false,
                assistantMessageID: notice.replyMessageID,
                onAccepted: { [weak self] in
                    accepted = true
                    self?.markAgentJobsReported(notice.jobIDs)
                }
            )
            if let error = result.error { throw AgentHubError.sendFailed(error) }
            if target == nil, let index = agentProfiles.firstIndex(where: { $0.id == agentID }) {
                agentProfiles[index].primarySessionId = result.threadId
                persistAgentHub()
            }
        } catch {
            logger.error("[Agents] could not deliver to agent=\(agentID.uuidString, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Claims a job's report for one handoff. `false` when its owner already has
    /// it, or it is on its way or queued in that conversation.
    func claimAgentJobReport(_ job: AgentJob, destination: String?) -> Bool {
        guard !(agentJob(id: job.id) ?? job).parentNotified, !agentJobReportsInFlight.contains(job.id) else { return false }
        if let destination, threadStore.loadQueue(sessionKey: destination).contains(where: { $0.reportedJobIDs?.contains(job.id) == true }) {
            markAgentJobsReported([job.id])
            return false
        }
        agentJobReportsInFlight.insert(job.id)
        return true
    }

    /// Records that the owner has been told, or that nothing is owed.
    func markAgentJobsReported(_ ids: [UUID]) {
        guard !ids.isEmpty else { return }
        agentJobReportsInFlight.subtract(ids)
        for index in agentJobs.indices where ids.contains(agentJobs[index].id) {
            agentJobs[index].parentNotified = true
        }
        persistAgentHub(immediately: true)
    }

    /// After launch, tells owners about successes and failures the last session
    /// recorded but never handed over, and sends on messages it left queued.
    func reconcileAgentJobReports() async {
        let queues = agentProfiles.flatMap { agent in
            allSessionSummaries.filter { $0.projectId == agent.id }
                .map { (id: $0.id, messages: threadStore.loadQueue(sessionKey: $0.id)) }
                .filter { !$0.messages.isEmpty }
        }
        let queuedIDs = Set(queues.flatMap(\.messages).flatMap { $0.reportedJobIDs ?? [] })
        markAgentJobsReported(agentJobs.filter { !$0.parentNotified && queuedIDs.contains($0.id) }.map(\.id))
        for queue in queues where queue.messages.first?.reportedJobIDs != nil {
            await flushNextQueuedMessageIfNeeded(sessionID: queue.id)
        }
        let unreported = agentJobs
            .filter { !$0.parentNotified && ($0.status == .succeeded || $0.status == .failed || ($0.status == .interrupted && $0.isAssignment)) }
            .sorted { ($0.finishedAt ?? $0.createdAt) < ($1.finishedAt ?? $1.createdAt) }
        for job in unreported { await reportAgentJob(job) }
        await deliverPendingReports()
    }
}
