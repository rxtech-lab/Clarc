import Foundation
import os
import RxCodeCore

// MARK: - Agents: assigned work and the turns that handle it

/// What a main agent asks for when it assigns work.
struct AgentWorkRequest {
    var title: String
    var prompt: String
    var doneWhen: String?
    /// Model of a new helper. Existing threads keep theirs.
    var config: TaskAgentConfig?
    /// A thread the user named.
    var threadID: String?
    /// A project for a new helper to work in.
    var projectID: UUID?
}

extension AppState {
    /// How long a finished turn must stay finished before its result counts, so
    /// RxCode's own continuation of the same work isn't reported as two.
    static var assignmentSettleDelay: Duration = .seconds(1)

    // MARK: Lookup

    /// The job and delivery behind a turn, when RxCode started it for an agent.
    func assignment(forTurn turnID: UUID?) -> (job: AgentJob, delivery: AgentJob.Delivery)? {
        guard let turnID else { return nil }
        for job in agentJobs where !job.deliveries.isEmpty {
            if let delivery = job.delivery(forTurn: turnID) { return (job, delivery) }
        }
        return nil
    }

    /// The assignment `sessionKey`'s running turn belongs to. `nil` for turns the
    /// user started, also in a thread that has assigned work.
    func activeAssignment(forSession sessionKey: String) -> (job: AgentJob, delivery: AgentJob.Delivery)? {
        let state = sessionStates[resolveCurrentSessionId(sessionKey)] ?? sessionStates[sessionKey]
        return assignment(forTurn: state?.activeStreamId)
    }

    /// Saves now and waits for it, for records that must exist before what
    /// follows can be seen outside RxCode.
    func commitAgentHub() async throws {
        persistAgentHub(immediately: true)
        let revision = agentHubSaveRevision
        await agentHubPersistenceTask?.value
        guard agentHubSavedRevision >= revision else {
            throw AgentHubError.sendFailed(String(localized: "RxCode couldn’t save the agent’s work. Check the workspace storage and try again."))
        }
    }

    func updateAgentJob(_ id: UUID, immediately: Bool = false, _ change: (inout AgentJob) -> Void) {
        guard let index = agentJobs.firstIndex(where: { $0.id == id }) else { return }
        change(&agentJobs[index])
        persistAgentHub(immediately: immediately)
    }

    func recordAgentJob(_ job: AgentJob) {
        agentJobs.insert(job, at: 0)
        agentJobs = AgentJob.pruned(agentJobs)
        persistAgentHub(immediately: true)
    }

    // MARK: Assigning

    /// Records work for a helper and starts handing it over. Returns at once.
    @discardableResult
    func assignWork(agentId: UUID, request: AgentWorkRequest, parentSessionId: String?) throws -> AgentJob {
        guard let agent = agentProfile(id: agentId) else { throw AgentHubError.unknownAgent }
        var job = AgentJob(
            agentId: agentId, kind: .subagent, title: request.title, prompt: request.prompt,
            parentSessionId: parentSessionId.map(resolveCurrentSessionId),
            agent: request.config ?? TaskAgentConfig()
        )
        job.completionCondition = request.doneWhen
        job.originMessageId = parentSessionId.flatMap {
            stateForSession(resolveCurrentSessionId($0)).messages.last { $0.role == .user }?.id
        }
        if let threadID = request.threadID {
            let id = resolveCurrentSessionId(threadID)
            let summary = try workerThread(id)
            guard agentOwning(projectId: summary.projectId)?.role != .conversation,
                  summary.threadLabel != ChatSession.codingPlanLabel else { throw AgentHubError.threadNotAssignable }
            job.sessionKey = id
            job.workerProjectId = summary.projectId
        } else if let projectID = request.projectID {
            guard projects.contains(where: { $0.id == projectID }) else { throw AgentHubError.unknownProject }
            job.workerProjectId = projectID
        } else {
            job.workerProjectId = agent.subagentProjectId
        }
        let delivery = AgentJob.Delivery(kind: .assignment, text: job.assignmentText)
        job.record(delivery)
        recordAgentJob(job)
        startDispatch(delivery.id, jobID: job.id)
        return job
    }

    /// Starts a new helper in the agent's own folder.
    @discardableResult
    func spawnSubagent(
        agentId: UUID, title: String, prompt: String, config: TaskAgentConfig? = nil, parentSessionId: String?
    ) throws -> AgentJob {
        try assignWork(agentId: agentId, request: .init(title: title, prompt: prompt, config: config), parentSessionId: parentSessionId)
    }

    /// Sends a correction or follow-up to the helper already doing `jobID`. Work
    /// still waiting in its thread is amended in place, so one turn handles both.
    @discardableResult
    func continueAssignment(_ jobID: UUID, text: String, kind: AgentJob.Delivery.Kind = .followUp, deliveryID: UUID = UUID()) throws -> AgentJob {
        guard let job = agentJob(id: jobID), job.projectGroupID == nil, job.isAssignment else { throw AgentHubError.unknownJob }
        if let sessionKey = job.sessionKey, !sessionKey.hasPrefix("pending-") { _ = try workerThread(resolveCurrentSessionId(sessionKey)) }
        if kind == .followUp, let waiting = job.deliveries.last(where: { $0.state == .queued || $0.state == .saved }),
           !assignmentDispatchesInFlight.contains(waiting.id) {
            let amended = waiting.text + "\n\n[Correction from \(agentProfile(id: job.agentId)?.displayName ?? "the main agent")]\n" + text
            updateAgentJob(jobID, immediately: true) { $0.updateDelivery(waiting.id) { $0.text = amended } }
            if waiting.state == .queued { editQueuedAssignment(waiting.id, sessionKey: job.sessionKey, text: amended) }
            return agentJob(id: jobID) ?? job
        }
        let delivery = AgentJob.Delivery(id: deliveryID, kind: kind, text: text)
        var isNew = false
        updateAgentJob(jobID, immediately: true) { job in
            isNew = job.record(delivery)
            guard isNew, !job.status.isActive else { return }
            // The same helper picks the work up again, with its thread's history.
            job.status = .queued
            job.finishedAt = nil
            job.errorMessage = nil
            job.parentNotified = false
        }
        if isNew { startDispatch(delivery.id, jobID: jobID) }
        return agentJob(id: jobID) ?? job
    }

    /// Sends an unconfirmed message again, because the user decided it is safe.
    func retryUnconfirmedDelivery(jobID: UUID) {
        guard let job = agentJob(id: jobID), job.projectGroupID == nil, let old = job.unconfirmedDelivery else { return }
        // A new id: the thread may already hold a message with the old one.
        let retry = AgentJob.Delivery(kind: old.kind, text: old.text)
        updateAgentJob(jobID, immediately: true) { job in
            job.updateDelivery(old.id) { $0.state = .cancelled; $0.finishedAt = .now }
            job.record(retry)
        }
        startDispatch(retry.id, jobID: jobID)
    }

    private func workerThread(_ sessionID: String) throws -> ChatSession.Summary {
        guard let summary = allSessionSummaries.first(where: { $0.id == sessionID }) else { throw AgentHubError.workerThreadDeleted }
        guard !summary.isArchived else { throw AgentHubError.workerThreadArchived }
        guard summary.projectId == Project.globalChatID || projects.contains(where: { $0.id == summary.projectId })
                || isAgentProject(summary.projectId) else { throw AgentHubError.workerProjectRemoved }
        if let folder = summary.worktreePath ?? sessionProject(id: summary.projectId)?.path,
           !FileManager.default.isReadableFile(atPath: folder) || !FileManager.default.isExecutableFile(atPath: folder) {
            throw AgentHubError.sendFailed(String(localized: "The worker’s folder is no longer accessible."))
        }
        return summary
    }

    // MARK: Dispatch

    func startDispatch(_ deliveryID: UUID, jobID: UUID) {
        guard assignmentDispatchesInFlight.insert(deliveryID).inserted else { return }
        let previous = agentJobTasks[jobID]
        agentJobTasks[jobID] = Task { [weak self] in
            await previous?.value
            await self?.dispatch(deliveryID, jobID: jobID)
            self?.assignmentDispatchesInFlight.remove(deliveryID)
        }
    }

    private func savedDelivery(_ deliveryID: UUID, jobID: UUID) -> (job: AgentJob, delivery: AgentJob.Delivery)? {
        guard let job = agentJob(id: jobID), job.status.isActive, !agentsBeingDeleted.contains(job.agentId),
              let delivery = job.deliveries.first(where: { $0.id == deliveryID }), delivery.state == .saved else { return nil }
        return (job, delivery)
    }

    /// Hands one saved delivery to the worker thread: into the running turn when
    /// that turn is this job's own, behind the thread's other work, or as a new turn.
    private func dispatch(_ deliveryID: UUID, jobID: UUID) async {
        do {
            // The assignment is on disk before anything can act on it.
            try await commitAgentHub()
            guard let (job, delivery) = savedDelivery(deliveryID, jobID: jobID) else { return }
            guard let sessionKey = job.sessionKey else { return try await dispatchToNewHelper(delivery, job: job) }

            let id = resolveCurrentSessionId(sessionKey)
            let summary = try workerThread(id)
            guard let project = sessionProject(id: summary.projectId) else { throw AgentHubError.workerProjectRemoved }
            await hydrateSessionIfNeeded(summary: summary, project: project)
            guard savedDelivery(deliveryID, jobID: jobID) != nil else { return }

            if delivery.kind == .followUp, let running = activeAssignment(forSession: id), running.job.id == jobID,
               try await steer(delivery, into: id, summary: summary, jobID: jobID) { return }
            guard let (_, current) = savedDelivery(deliveryID, jobID: jobID) else { return }

            func isBusy(_ key: String) -> Bool {
                let state = stateForSession(key)
                return state.isStreaming || state.queueDispatchInProgress || !threadStore.loadQueue(sessionKey: key).isEmpty
            }
            if !isBusy(resolveCurrentSessionId(id)) {
                try await markSending(deliveryID, jobID: jobID)
                let key = resolveCurrentSessionId(id)
                // Saving let other work in; the thread keeps it and this waits.
                if !isBusy(key), agentJob(id: jobID)?.status.isActive == true {
                    return try await startTurn(current, jobID: jobID, threadID: key)
                }
            }
            queueDelivery(deliveryID, jobID: jobID, sessionID: resolveCurrentSessionId(id))
        } catch {
            await failDelivery(deliveryID, jobID: jobID, error: error)
        }
    }

    private func markSending(_ deliveryID: UUID, jobID: UUID) async throws {
        updateAgentJob(jobID) { job in
            job.updateDelivery(deliveryID) { $0.state = .sending }
        }
        try await commitAgentHub()
    }

    private func dispatchToNewHelper(_ delivery: AgentJob.Delivery, job: AgentJob) async throws {
        guard let agent = agentProfile(id: job.agentId) else { throw AgentHubError.unknownAgent }
        let projectID = job.workerProjectId ?? agent.subagentProjectId
        let isOwnFolder = projectID == agent.subagentProjectId
        guard isOwnFolder || projects.contains(where: { $0.id == projectID }) else { throw AgentHubError.workerProjectRemoved }
        if isOwnFolder { try await ensureAgentWorkingDirectory(agent) }
        // A new thread is created under this key, so a quit can still find it.
        updateAgentJob(job.id) { $0.sessionKey = "pending-\(delivery.id.uuidString)" }
        try await markSending(delivery.id, jobID: job.id)
        guard agentJob(id: job.id)?.status.isActive == true else { return }
        try await startTurn(delivery, jobID: job.id, threadID: nil, projectID: projectID, config: helperConfig(job, agent: agent))
    }

    /// The model of a new helper: the one named for the job, else the agent's
    /// helper model, else the agent's own.
    func helperConfig(_ job: AgentJob, agent: AgentProfile) -> TaskAgentConfig {
        if job.agent.isAssigned { return job.agent }
        if let helper = agent.helperAgent, helper.isAssigned { return helper }
        return resolvedAgentConfig(agent)
    }

    private func startTurn(
        _ delivery: AgentJob.Delivery, jobID: UUID, threadID: String?, projectID: UUID? = nil, config: TaskAgentConfig = TaskAgentConfig()
    ) async throws {
        updateAgentJob(jobID) { job in
            job.status = .running
            if job.startedAt == nil { job.startedAt = .now }
        }
        let isNew = threadID == nil
        let result = try await sendCrossProject(
            projectId: projectID, threadId: threadID, prompt: delivery.text, displayText: delivery.text,
            messageID: delivery.id, streamID: delivery.id,
            agentProvider: config.provider, model: config.model, effort: config.effort, permissionMode: config.permissionMode,
            waitForResponse: false, timeoutSeconds: 60,
            parentThreadId: isNew ? agentJob(id: jobID)?.parentSessionId : nil,
            threadLabel: isNew ? AgentJob.subagentThreadLabel : nil
        )
        if let error = result.error { throw AgentHubError.sendFailed(error) }
        updateAgentJob(jobID, immediately: true) { $0.sessionKey = resolveCurrentSessionId(result.threadId) }
        if let groupID = agentJob(id: jobID)?.projectGroupID {
            do {
                try await threadStore.groupLedger.updateReceipt(groupID: groupID, attempt: jobID,
                                                                 session: resolveCurrentSessionId(result.threadId))
            } catch { groupServiceError = error.localizedDescription }
        }
        logger.info("[Agents] job=\(jobID.uuidString, privacy: .public) turn=\(delivery.id.uuidString, privacy: .public) thread=\(result.threadId, privacy: .public)")
        // Cancelled while the thread was being opened: stop what just started.
        if agentJob(id: jobID)?.status.isActive != true { await stopAssignmentTurn(jobID: jobID, sessionKey: result.threadId) }
    }

    /// Adds a follow-up to the job's own running turn. `false` when the provider
    /// takes no live input, and the message goes to the queue instead.
    private func steer(_ delivery: AgentJob.Delivery, into sessionID: String, summary: ChatSession.Summary, jobID: UUID) async throws -> Bool {
        guard let turnID = sessionStates[sessionID]?.activeStreamId else { return false }
        try await markSending(delivery.id, jobID: jobID)
        let delivered = await steerActiveStream(
            text: delivery.text, attachments: [], sessionID: resolveCurrentSessionId(sessionID), projectID: summary.projectId,
            fallbackProvider: summary.agentProvider, preparedPrompt: delivery.text, messageID: delivery.id
        )
        updateAgentJob(jobID, immediately: true) { job in
            job.updateDelivery(delivery.id) {
                $0.state = delivered ? .accepted : .saved
                if delivered { $0.turnIDs.append(turnID); $0.acceptedAt = .now }
            }
        }
        return delivered
    }

    private func queueDelivery(_ deliveryID: UUID, jobID: UUID, sessionID: String) {
        guard let delivery = agentJob(id: jobID)?.deliveries.first(where: { $0.id == deliveryID }), delivery.state.isOpen else { return }
        updateAgentJob(jobID, immediately: true) { $0.updateDelivery(deliveryID) { $0.state = .queued } }
        if !threadStore.loadQueue(sessionKey: sessionID).contains(where: { $0.id == deliveryID }) {
            let message = QueuedMessage(id: deliveryID, text: delivery.text, attachments: [], assignmentJobID: jobID)
            threadStore.appendQueued(sessionKey: sessionID, message: message)
            appendToWindowQueueMirrors(sessionID: sessionID, message: message)
            broadcastMobileSessionStatus(sessionID: sessionID)
        }
        // Does nothing while the thread is busy; the end of its turn flushes the queue.
        Task { await flushNextQueuedMessageIfNeeded(sessionID: sessionID) }
    }

    private func editQueuedAssignment(_ id: UUID, sessionKey: String?, text: String) {
        threadStore.editQueued(id: id, text: text)
        guard let sessionID = sessionKey.map(resolveCurrentSessionId) else { return }
        for window in registeredWindows() {
            if let index = window.messageQueue.firstIndex(where: { $0.id == id }) { window.messageQueue[index].text = text }
            if let index = window.draftQueues[sessionID]?.firstIndex(where: { $0.id == id }) { window.draftQueues[sessionID]?[index].text = text }
        }
        broadcastMobileSessionStatus(sessionID: sessionID)
    }

    /// Called as the thread's queue reaches an assignment. `false` when the job
    /// no longer wants it, and the thread moves on.
    func prepareQueuedAssignment(_ message: QueuedMessage) async -> Bool {
        guard let jobID = message.assignmentJobID else { return true }
        guard let job = agentJob(id: jobID), job.status.isActive,
              job.deliveries.first(where: { $0.id == message.id })?.state.isOpen == true else { return false }
        updateAgentJob(jobID) { job in
            job.status = .running
            if job.startedAt == nil { job.startedAt = .now }
        }
        do { try await markSending(message.id, jobID: jobID) } catch {
            await failDelivery(message.id, jobID: jobID, error: error)
            return false
        }
        return agentJob(id: jobID)?.status.isActive == true
    }

    /// The user removed an assignment from the thread's queue, which cancels it.
    func queuedAssignmentRemoved(_ id: UUID) {
        guard let job = agentJobs.first(where: { $0.deliveries.contains { $0.id == id && $0.state == .queued } }) else { return }
        updateAgentJob(job.id, immediately: true) { $0.updateDelivery(id) { $0.state = .cancelled; $0.finishedAt = .now } }
        guard agentJob(id: job.id)?.openDeliveries.isEmpty == true, nextCheck(forAssignment: job.id) == nil else { return }
        Task { await finishAgentJob(job.id, status: .cancelled, summary: job.resultSummary, error: String(localized: "Removed from the thread’s queue.")) }
    }

    private func failDelivery(_ deliveryID: UUID, jobID: UUID, error: Error) async {
        updateAgentJob(jobID) { $0.updateDelivery(deliveryID) { if $0.state.isOpen { $0.state = .failed; $0.finishedAt = .now } } }
        guard agentJob(id: jobID)?.status.isActive == true else { return }
        await finishAgentJob(jobID, status: .failed, summary: agentJob(id: jobID)?.resultSummary, error: error.localizedDescription)
    }

    // MARK: Turn events

    /// The thread got its permanent id. Saved at once, since the old id can't be
    /// resolved after a restart.
    func renameAgentThread(from oldID: String, to newID: String) {
        var changed = false
        for index in agentJobs.indices {
            if agentJobs[index].sessionKey == oldID { agentJobs[index].sessionKey = newID; changed = true }
            if agentJobs[index].parentSessionId == oldID { agentJobs[index].parentSessionId = newID; changed = true }
        }
        for index in agentProfiles.indices where agentProfiles[index].primarySessionId == oldID {
            agentProfiles[index].primarySessionId = newID
            changed = true
        }
        for index in agentMessageBatches.indices where agentMessageBatches[index].sessionId == oldID {
            agentMessageBatches[index].sessionId = newID
            changed = true
        }
        if changed { persistAgentHub(immediately: true) }
    }

    /// Links RxCode's own continuation of a turn (unfinished todos, a failing
    /// check) to the same delivery.
    func linkContinuation(_ turnID: UUID, of previousTurnID: UUID?) {
        guard turnID != previousTurnID, let (job, delivery) = assignment(forTurn: previousTurnID) else { return }
        updateAgentJob(job.id, immediately: true) { $0.updateDelivery(delivery.id) { $0.turnIDs.append(turnID) } }
    }

    /// The provider started on the turn. From here on it is never sent again.
    func assignmentTurnAccepted(_ turnID: UUID) {
        guard let (job, delivery) = assignment(forTurn: turnID), delivery.acceptedAt == nil else { return }
        updateAgentJob(job.id, immediately: true) { $0.updateDelivery(delivery.id) { $0.state = .accepted; $0.acceptedAt = .now } }
    }

    /// A turn's stream ended and everything RxCode does after it is done.
    func assignmentTurnEnded(_ turnID: UUID) {
        let stopped = stoppedAssignmentTurns.remove(turnID) != nil
        guard let (job, delivery) = assignment(forTurn: turnID), job.isAssignment, delivery.state.isOpen else { return }
        Task { [weak self] in
            try? await Task.sleep(for: Self.assignmentSettleDelay)
            guard let self else { return }
            if let key = agentJob(id: job.id)?.sessionKey, activeAssignment(forSession: key)?.delivery.id == delivery.id { return }
            await settleDelivery(delivery.id, jobID: job.id, stoppedByUser: stopped)
        }
    }

    /// Records how a delivery's turn went and tells the main agent. Only the
    /// first call for a delivery does anything.
    func settleDelivery(_ deliveryID: UUID, jobID: UUID, stoppedByUser: Bool = false, cutOff: Bool = false) async {
        guard let sessionKey = agentJob(id: jobID)?.sessionKey else { return }
        let messages = await agentThreadMessages(resolveCurrentSessionId(sessionKey))
        guard let job = agentJob(id: jobID), job.status.isActive,
              let delivery = job.deliveries.first(where: { $0.id == deliveryID }), delivery.state.isOpen else { return }
        let outcome = AgentTurnOutcome(messages: messages, delivery: delivery, job: job)
        let error: String? = if stoppedByUser { String(localized: "The helper was stopped.") }
            else if cutOff { String(localized: "RxCode quit while the helper was working. What it had started may be incomplete.") }
            else { outcome.error }

        if let groupID = job.projectGroupID {
            let result = GroupLedger.Outcome(phase: error == nil ? .complete : .failed,
                                             text: error ?? outcome.text, handoff: outcome.handoff)
            do {
                try await threadStore.groupLedger.updateReceipt(groupID: groupID, attempt: jobID,
                                                                 session: sessionKey, result: result)
            } catch { groupServiceError = error.localizedDescription }
            guard agentJob(id: jobID)?.status.isActive == true else { return }
        }
        // Corrections taken by this turn end with it.
        let turns = Set(delivery.turnIDs)
        updateAgentJob(jobID) { job in
            for index in job.deliveries.indices where job.deliveries[index].state.isOpen && !turns.isDisjoint(with: job.deliveries[index].turnIDs) {
                job.deliveries[index].state = error == nil ? .finished : .failed
                job.deliveries[index].finishedAt = .now
            }
            job.groupHandoff = outcome.handoff
            job.resultSummary = outcome.text.map(AgentJob.trimmed) ?? job.resultSummary
        }
        let continues = agentJob(id: jobID).map { !$0.openDeliveries.isEmpty || $0.unconfirmedDelivery != nil } == true
            || nextCheck(forAssignment: jobID) != nil
            || agentJobs.contains { $0.parentJobId == jobID && $0.status.isActive }
        guard !stoppedByUser, continues else {
            let status: AgentJob.Status = stoppedByUser ? .cancelled : cutOff ? .interrupted : error == nil ? .succeeded : .failed
            updateAgentJob(jobID, immediately: true) { job in
                let report = AgentJob.Report(
                    kind: error == nil ? .result : .failure,
                    text: outcome.text ?? error ?? "",
                    deliveryID: deliveryID,
                    isClosed: status == .cancelled
                )
                job.record(report)
            }
            return await finishAgentJob(jobID, status: status, summary: outcome.text, error: error)
        }
        // Keep the worker delivery link separate from the main agent’s report turn.
        let text = [error, outcome.text].compactMap(\.self).joined(separator: "\n")
        await report(AgentJob.Report(kind: error == nil ? .update : .failure, text: text, deliveryID: deliveryID), jobID: jobID)
    }

    // MARK: Cancelling

    /// Ends what a job still owes its thread. Queued messages are taken back; a
    /// turn is stopped only when it is this job's.
    func withdrawAssignment(_ job: AgentJob) async {
        let sessionID = job.sessionKey.map(resolveCurrentSessionId)
        for delivery in job.openDeliveries where delivery.state == .queued {
            threadStore.removeQueued(id: delivery.id)
            if let sessionID { evictFromWindowQueueMirrors(sessionID: sessionID, queuedID: delivery.id) }
        }
        if let sessionID { broadcastMobileSessionStatus(sessionID: sessionID) }
        let ownsTurn = sessionID.flatMap { activeAssignment(forSession: $0) }?.job.id == job.id
        updateAgentJob(job.id, immediately: true) { job in
            for index in job.deliveries.indices where job.deliveries[index].state.isOpen || job.deliveries[index].state == .unconfirmed {
                job.deliveries[index].state = .cancelled
                job.deliveries[index].finishedAt = .now
            }
            job.approvals = []
        }
        if ownsTurn, let sessionID { await stopAgentThread(sessionID) }
    }

    private func stopAssignmentTurn(jobID: UUID, sessionKey: String) async {
        guard activeAssignment(forSession: sessionKey)?.job.id == jobID else { return }
        await stopAgentThread(sessionKey)
    }

    // MARK: Checks

    func nextCheck(forAssignment jobID: UUID) -> ScheduledTask? {
        scheduledTasks.filter { $0.assignmentId == jobID && $0.isEnabled }.min { ($0.dueAt ?? .distantFuture) < ($1.dueAt ?? .distantFuture) }
    }

    /// Saves a later check of the assignment, delivered to its own thread.
    @discardableResult
    func scheduleCheck(jobID: UUID, at date: Date, reason: String, prompt: String) throws -> ScheduledTask {
        guard let job = agentJob(id: jobID), job.status.isActive else { throw AgentHubError.unknownJob }
        var task = ScheduledTask(projectId: job.workerProjectId, name: job.displayTitle, prompt: prompt, cronExpression: "")
        task.dueAt = date
        task.timeZoneIdentifier = TimeZone.current.identifier
        task.agentId = job.agentId
        task.assignmentId = jobID
        task.checkReason = reason
        upsertScheduledTask(task)
        return task
    }

    func clearChecks(forAssignment jobID: UUID) {
        for task in scheduledTasks where task.assignmentId == jobID { deleteScheduledTask(id: task.id) }
    }

    /// Delivers every check of one assignment that has come due as a single
    /// message, including ones missed while RxCode was closed. The check's id is
    /// the delivery's id, so firing twice records it once.
    func deliverDueChecks(_ tasks: [ScheduledTask], jobID: UUID) {
        let due = tasks.sorted {
            if $0.dueAt == $1.dueAt { return $0.id.uuidString < $1.id.uuidString }
            return ($0.dueAt ?? .distantPast) < ($1.dueAt ?? .distantPast)
        }
        guard let first = due.first else { return }
        // Keep the original timers through the durable delivery handoff. A
        // restart in between sees the same check ID and coalesces it again.
        func retireTimers() {
            removeAssignmentChecks(Set(due.map(\.id)))
        }
        guard let job = agentJob(id: jobID), job.status.isActive else { return retireTimers() }
        if job.deliveries.contains(where: { $0.id == first.id }) {
            if !agentHubHasUnsavedChanges { retireTimers() }
            return
        }
        guard let sessionKey = job.sessionKey else { return }
        do {
            _ = try workerThread(resolveCurrentSessionId(sessionKey))
        } catch {
            stopMonitoring(jobID, reason: error.localizedDescription)
            return
        }
        let reasons = due.map { task in
            let reason = task.checkReason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return [reason, task.prompt].filter { !$0.isEmpty }.joined(separator: "\n")
        }.filter { !$0.isEmpty }
        let late = first.dueAt.map { Date.now.timeIntervalSince($0) > 120 } == true
        var text = "[Check] You asked to be woken for this assignment.\n" + reasons.joined(separator: "\n")
        if late { text += "\n(This check is overdue because RxCode wasn't running.)" }
        text += "\nIf nothing has changed, say so briefly. Ask for another check if there is more to wait for."
        do {
            try continueAssignment(jobID, text: text, kind: .check, deliveryID: first.id)
            let revision = agentHubSaveRevision
            let save = agentHubPersistenceTask
            Task {
                await save?.value
                if agentHubSavedRevision >= revision { retireTimers() }
            }
        } catch {
            stopMonitoring(jobID, reason: error.localizedDescription)
        }
    }

    /// The thread can't be checked anymore. The reason stays on the assignment.
    private func stopMonitoring(_ jobID: UUID, reason: String) {
        Task {
            await finishAgentJob(jobID, status: .failed, summary: agentJob(id: jobID)?.resultSummary,
                                 error: String(localized: "Monitoring stopped. \(reason)"))
        }
    }

    // MARK: Recovery

    /// After launch, works out how far each open delivery got before the last
    /// quit. Only ones that provably never left RxCode are sent.
    func recoverAssignments() async {
        for job in agentJobs where job.isAssignment && job.status.isActive && !job.deliveries.isEmpty {
            let sessionID = job.sessionKey.map(resolveCurrentSessionId)
            let messages = if let sessionID { await agentThreadMessages(sessionID) } else { [ChatMessage]() }
            let queue = sessionID.map { threadStore.loadQueue(sessionKey: $0) } ?? []
            updateAgentJob(job.id) { $0.approvals = [] }
            for delivery in job.openDeliveries {
                guard agentJob(id: job.id)?.deliveries.first(where: { $0.id == delivery.id })?.state == delivery.state else { continue }
                if job.projectGroupID != nil && delivery.state == .saved { continue }
                if queue.contains(where: { $0.id == delivery.id }) {
                    updateAgentJob(job.id) { $0.updateDelivery(delivery.id) { $0.state = .queued } }
                    continue
                }
                let outcome = AgentTurnOutcome(messages: messages, delivery: delivery, job: job)
                let isUnfinished = allSessionSummaries.first { $0.id == sessionID }?.hasUnfinishedTurn == true
                switch delivery.state {
                case .sending, .accepted:
                    if outcome.hasReply, !isUnfinished || !outcome.isLatest {
                        await settleDelivery(delivery.id, jobID: job.id)
                    } else if job.projectGroupID == nil && (outcome.hasReply || delivery.state == .accepted) {
                        await settleDelivery(delivery.id, jobID: job.id, cutOff: true)
                    } else {
                        updateAgentJob(job.id, immediately: true) { $0.updateDelivery(delivery.id) { $0.state = .unconfirmed } }
                    }
                default:
                    updateAgentJob(job.id) { job in
                        job.updateDelivery(delivery.id) { $0.state = .saved }
                        // A helper whose thread was never created starts fresh.
                        if job.sessionKey?.hasPrefix("pending-") == true, !outcome.isFound { job.sessionKey = nil }
                    }
                    startDispatch(delivery.id, jobID: job.id)
                }
            }
            if let sessionID, queue.first?.assignmentJobID != nil { await flushNextQueuedMessageIfNeeded(sessionID: sessionID) }
            if let current = agentJob(id: job.id), current.status.isActive, current.openDeliveries.isEmpty,
               current.unconfirmedDelivery == nil, nextCheck(forAssignment: job.id) == nil, current.resultSummary != nil {
                // Its last turn was recorded, but not that the work was over.
                await finishAgentJob(job.id, status: .succeeded, summary: current.resultSummary, error: nil)
            }
        }
        await deliverPendingReports()
    }

    // MARK: Presentation

    /// Where an assignment stands, for the Subagents list here and on phones.
    func assignmentPresentation(_ job: AgentJob) -> AgentJob.Presentation {
        let sessionID = job.sessionKey.map(resolveCurrentSessionId)
        let summary = sessionID.flatMap { id in allSessionSummaries.first { $0.id == id } }
        let projectID = summary?.projectId ?? job.workerProjectId
        let isHelperFolder = projectID.flatMap { agentOwning(projectId: $0) } != nil
        let check = nextCheck(forAssignment: job.id)
        var value = AgentJob.Presentation(
            phase: .working, ownerName: agentProfile(id: job.agentId)?.displayName ?? "",
            projectName: projectID.flatMap { sessionProject(id: $0)?.name }, threadTitle: summary?.title,
            nextCheckAt: check?.dueAt, checkReason: check?.checkReason
        )
        if isHelperFolder { value.projectName = nil }
        guard job.status.isActive else { value.phase = .ended; return value }
        let isWorking = sessionID.map { sessionActivity[$0]?.isStreaming == true && activeAssignment(forSession: $0)?.job.id == job.id } == true
        if let approval = job.pendingApproval {
            value.phase = approval.isQuestion ? .needsAnswer : .needsApproval
        } else if job.unconfirmedDelivery != nil {
            value.phase = .deliveryUnconfirmed
        } else if isWorking {
            value.phase = .working
        } else if let queued = job.openDeliveries.first(where: { $0.state == .queued }), let sessionID {
            value.phase = .waiting
            value.waitingFor = workAhead(of: queued.id, in: sessionID)
        } else if job.openDeliveries.isEmpty, check != nil {
            value.phase = .monitoring
        }
        return value
    }

    /// What the thread does before it gets to a queued message.
    private func workAhead(of deliveryID: UUID, in sessionID: String) -> String {
        func short(_ text: String) -> String {
            let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
            return line.count > 60 ? String(line.prefix(59)) + "…" : line
        }
        if sessionActivity[sessionID]?.isStreaming == true {
            if let running = activeAssignment(forSession: sessionID) { return running.job.displayTitle }
            if let message = sessionStates[sessionID]?.messages.last(where: { $0.role == .user }) { return short(message.content) }
        }
        let ahead = threadStore.loadQueue(sessionKey: sessionID).prefix { $0.id != deliveryID }.last
        if let ahead { return ahead.assignmentJobID.flatMap { agentJob(id: $0)?.displayTitle } ?? short(ahead.text) }
        return String(localized: "the thread to be free")
    }
}

/// What a worker thread's transcript says about one delivery's turn.
struct AgentTurnOutcome {
    /// The message is in the thread.
    var isFound = false
    var handoff: GroupHandoff?
    /// The worker produced something after it.
    var hasReply = false
    /// No later message follows, so the thread's last turn is this one.
    var isLatest = true
    var text: String?
    var error: String?

    init(messages: [ChatMessage], delivery: AgentJob.Delivery, job: AgentJob) {
        // Claude's own log has no RxCode message ids, so a reloaded thread is
        // matched by text.
        func clean(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
        let target = clean(delivery.text)
        let start: Int
        if let exact = messages.firstIndex(where: { $0.id == delivery.id }) {
            start = exact
        } else {
            // A repeated prompt in a provider transcript does not establish
            // which turn accepted this delivery. Leave uncertain sends open.
            let candidates = messages.indices.filter { index in
                let message = messages[index]
                return message.role == .user && message.timestamp >= delivery.createdAt
                    && clean(message.content) == target
            }
            guard candidates.count == 1, let unique = candidates.first else { return }
            start = unique
        }
        isFound = true
        // A message the running turn took is part of it: one of this job's
        // corrections, or one written while the reply before it was unfinished.
        let turns = Set(delivery.turnIDs)
        let corrections = Set(job.deliveries.filter { !turns.isDisjoint(with: $0.turnIDs) }.map(\.id))
        let end = messages.indices.dropFirst(start + 1).first { index in
            guard messages[index].role == .user, !corrections.contains(messages[index].id) else { return false }
            let previous = messages[index - 1]
            return previous.role != .assistant || previous.isResponseComplete || previous.isError
        }
        isLatest = end == nil
        let turn = messages[(start + 1) ..< (end ?? messages.endIndex)].filter { $0.role == .assistant }
        if job.projectGroupID != nil {
            handoff = turn.flatMap(\.toolCalls).compactMap(GroupTurnTools.completed).first
        }
        hasReply = !turn.isEmpty
        text = turn.last { !$0.isError && !clean($0.content).isEmpty }?.content
        error = turn.last.flatMap { $0.isError ? $0.content : nil }
    }
}
