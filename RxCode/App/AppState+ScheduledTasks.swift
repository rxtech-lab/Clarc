import Foundation
import RxCodeCore
import os

extension AppState {

    // MARK: - Scheduled Tasks

    func loadScheduledTasksFromDisk() async {
        scheduledTasks = await persistence.loadScheduledTasks()
        scheduledTaskRuns = ScheduledTaskRun.pruned(
            ScheduledTaskRun.restored(await persistence.loadScheduledTaskRuns())
        )
        for task in scheduledTasks where task.dueAt != nil && task.claimedAt != nil && task.lastRunAt == nil && task.pendingPetReport == nil {
            if !scheduledTaskRuns.contains(where: { $0.taskId == task.id }) {
                scheduledTaskRuns.append(ScheduledTaskRun(taskId: task.id, projectId: task.projectId, status: .interrupted,
                    finishedAt: .now, errorMessage: "The app stopped after claiming this one-off task. It was not automatically executed again."))
            }
        }
    }

    /// Inserts `task`, or replaces the stored task with the same id, and
    /// persists the list.
    func upsertScheduledTask(_ task: ScheduledTask) {
        var task = task
        task.updatedAt = .now
        if let idx = scheduledTasks.firstIndex(where: { $0.id == task.id }) {
            scheduledTasks[idx] = task
        } else {
            scheduledTasks.append(task)
            AnalyticsService.shared.log(.scheduledTaskCreated)
        }
        saveScheduledTasks()
    }

    func setScheduledTaskEnabled(id: UUID, _ enabled: Bool) {
        guard let idx = scheduledTasks.firstIndex(where: { $0.id == id }),
              scheduledTasks[idx].isEnabled != enabled
        else { return }
        if enabled && scheduledTasks[idx].dueAt != nil && scheduledTasks[idx].claimedAt != nil { return }
        scheduledTasks[idx].isEnabled = enabled
        scheduledTasks[idx].updatedAt = .now
        saveScheduledTasks()
    }

    func deleteScheduledTask(id: UUID) {
        (scheduledPetReportReceiver ?? .shared).cancelScheduledReport(id: id)
        scheduledTasks.removeAll { $0.id == id }
        saveScheduledTasks()
        if scheduledTaskRuns.contains(where: { $0.taskId == id }) {
            scheduledTaskRuns.removeAll { $0.taskId == id }
            saveScheduledTaskRuns()
        }
    }

    /// Retire a coalesced group together so a restart cannot see half its timers.
    func removeAssignmentChecks(_ ids: Set<UUID>) {
        let previousCount = scheduledTasks.count
        scheduledTasks.removeAll { $0.assignmentId != nil && ids.contains($0.id) }
        if scheduledTasks.count != previousCount { saveScheduledTasks() }
    }

    /// Drops every scheduled task of a project being removed.
    func deleteScheduledTasks(projectId: UUID) {
        guard scheduledTasks.contains(where: { $0.projectId == projectId }) else { return }
        let ids = Set(scheduledTasks.filter { $0.projectId == projectId }.map(\.id))
        for id in ids { (scheduledPetReportReceiver ?? .shared).cancelScheduledReport(id: id) }
        scheduledTasks.removeAll { $0.projectId == projectId }
        saveScheduledTasks()
        scheduledTaskRuns.removeAll { ids.contains($0.taskId) }
        saveScheduledTaskRuns()
    }

    /// The agent a run of `task` uses: its own model, else the default task
    /// agent resolved at run time.
    func resolvedAgent(for task: ScheduledTask) -> TaskAgentConfig {
        task.agent.isAssigned ? task.agent : defaultTaskAgent()
    }

    // MARK: - Scheduler

    /// Cron checks stay coalesced; one-off instants and pending reports are checked each second.
    static let scheduledTaskCheckInterval: Duration = .seconds(20)

    /// Starts the loop that runs enabled tasks when their schedule comes due.
    /// Missed cron fires while closed are skipped. Unclaimed overdue one-offs run after
    /// launch/wake; claimed one-offs are never silently repeated after interruption.
    func startScheduledTaskTimer() {
        guard scheduledTaskTimer == nil else { return }
        scheduledTaskTimer = Task { [weak self] in
            // Fires between one check and the next run once.
            var lastCheck = Date.now
            self?.runDueScheduledTasks(since: lastCheck, now: lastCheck, includeRecurring: false)
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                let now = Date.now
                let includeRecurring = now.timeIntervalSince(lastCheck) >= 20
                self?.runDueScheduledTasks(since: lastCheck, now: now, includeRecurring: includeRecurring)
                if includeRecurring { lastCheck = now }
                self?.deliverPendingPetReports()
            }
        }
    }

    /// Runs every enabled task whose schedule fired after `since` and by `now`.
    func runDueScheduledTasks(since: Date, now: Date, includeRecurring: Bool = true) {
        let due = dueScheduledTasks(since: since, now: now, includeRecurring: includeRecurring)
        // Checks go to their assignment's thread, all that are due as one.
        for (jobID, checks) in Dictionary(grouping: due.filter { $0.assignmentId != nil }, by: { $0.assignmentId ?? $0.id }) {
            deliverDueChecks(checks, jobID: jobID)
        }
        for task in due where task.assignmentId == nil {
            if task.isPetSchedule {
                guard let index = scheduledTasks.firstIndex(where: { $0.id == task.id }) else { continue }
                scheduledTasks[index].claimedAt = now
                if task.dueAt != nil { scheduledTasks[index].isEnabled = false }
                scheduledPetChecksInFlight.insert(task.id)
                let claimed = scheduledTasks[index]
                Task { [weak self] in await self?.executePetScheduledReport(claimed) }
                continue
            }
            logger.info("[Scheduled] firing task \(task.id.uuidString, privacy: .public)")
            Task { [weak self] in
                await self?.runScheduledTask(task, trigger: .schedule)
            }
        }
    }

    /// Enabled, idle tasks whose schedule fired after `since` and by `now`.
    func dueScheduledTasks(since: Date, now: Date, calendar: Calendar = .current, includeRecurring: Bool = true) -> [ScheduledTask] {
        scheduledTasks.filter { task in
            guard task.isEnabled,
                  task.dueAt != nil || includeRecurring,
                  !scheduledPetChecksInFlight.contains(task.id),
                  !task.isPetSchedule || task.pendingPetReport == nil,
                  !isScheduledTaskRunning(task.id),
                  let next = task.nextRunDate(after: since, calendar: calendar)
            else { return false }
            return next <= now
        }
    }

    // MARK: - Running

    /// Starts one run of `task` in a new chat thread of its project (or Chat
    /// when it has none), with its model and notification setting, and
    /// records it in the task's run history. Returns the session key the run
    /// opened, or `nil` when it couldn't start.
    @discardableResult
    func runScheduledTask(_ task: ScheduledTask, trigger: ScheduledTaskRun.Trigger = .schedule) async -> String? {
        if task.isPetSchedule {
            guard !scheduledPetChecksInFlight.contains(task.id),
                  let index = scheduledTasks.firstIndex(where: { $0.id == task.id }),
                  task.dueAt == nil || task.claimedAt == nil else { return nil }
            scheduledTasks[index].claimedAt = .now
            if task.dueAt != nil { scheduledTasks[index].isEnabled = false }
            scheduledPetChecksInFlight.insert(task.id)
            await executePetScheduledReport(scheduledTasks[index])
            return nil
        }
        if let jobID = task.assignmentId {
            deliverDueChecks([task], jobID: jobID)
            return agentJob(id: jobID)?.sessionKey
        }
        // An agent's schedule runs as one of its subagents, which reports back.
        if let agentId = task.agentId {
            return await runAgentScheduledTask(task, agentId: agentId, trigger: trigger)
        }
        let project: Project
        if let projectId = task.projectId {
            guard let found = projects.first(where: { $0.id == projectId }) else {
                logger.error("[Scheduled] no project for task \(task.id.uuidString, privacy: .public)")
                recordScheduledTaskRun(ScheduledTaskRun(
                    taskId: task.id, projectId: task.projectId, trigger: trigger,
                    status: .failed, finishedAt: .now,
                    errorMessage: String(localized: "The task's project no longer exists.")
                ))
                return nil
            }
            project = found
        } else {
            project = globalChatProject
        }
        // Like board tasks, the stream only needs a background window.
        let window = WindowState()
        window.selectedProject = project
        let agent = resolvedAgent(for: task)
        if let model = agent.model, !model.isEmpty {
            setSessionModel(model, provider: agent.provider, in: window)
        } else if let provider = agent.provider {
            window.sessionAgentProvider = provider
        }
        if let effort = agent.effort, !effort.isEmpty {
            let provider = effectiveModelSelection(in: window).provider
            await loadReasoningLevels(for: provider)
            updateSessionEffort(await sanitizedEffort(effort, for: provider), in: window)
        }
        if let mode = agent.permissionMode {
            setSessionPermissionMode(mode, in: window)
        }

        let startedAt = Date.now
        _ = await sendPrompt(task.runPrompt, displayText: task.prompt, in: window)
        guard let sessionKey = window.currentSessionId else {
            logger.error("[Scheduled] no session opened for task \(task.id.uuidString, privacy: .public)")
            recordScheduledTaskRun(ScheduledTaskRun(
                taskId: task.id, projectId: task.projectId, trigger: trigger,
                status: .failed, startedAt: startedAt, finishedAt: .now,
                errorMessage: String(localized: "The agent run couldn't start.")
            ))
            return nil
        }
        if let idx = scheduledTasks.firstIndex(where: { $0.id == task.id }) {
            scheduledTasks[idx].lastRunAt = startedAt
            saveScheduledTasks()
        }
        let run = ScheduledTaskRun(
            taskId: task.id, projectId: task.projectId, sessionKey: sessionKey,
            trigger: trigger, startedAt: startedAt
        )
        recordScheduledTaskRun(run)
        Task { [weak self] in
            await self?.finishScheduledTaskRun(id: run.id, sessionKey: sessionKey)
        }
        if task.notification != .none {
            // The run owns its notification, so the automatic briefing
            // notification leaves it alone.
            scheduledRunNotificationSessions[sessionKey] = task.notification
        }
        if task.notification == .completionReport {
            Task { [weak self] in
                await self?.sendScheduledTaskCompletionReport(task, sessionKey: sessionKey, startedAt: startedAt)
            }
        }
        return sessionKey
    }

    /// One run of an agent-owned schedule: a subagent thread in the agent's
    /// subagent project, recorded in the run history like any other run.
    private func runAgentScheduledTask(
        _ task: ScheduledTask,
        agentId: UUID,
        trigger: ScheduledTaskRun.Trigger
    ) async -> String? {
        let startedAt = Date.now
        guard let agent = agentProfile(id: agentId) else {
            recordScheduledTaskRun(ScheduledTaskRun(
                taskId: task.id, projectId: nil, trigger: trigger, status: .failed, finishedAt: .now,
                errorMessage: String(localized: "The schedule's agent no longer exists.")
            ))
            return nil
        }
        // Marked before the launch, which can take a while, so a one-off
        // isn't picked up again by the next scheduler tick.
        if let idx = scheduledTasks.firstIndex(where: { $0.id == task.id }) {
            scheduledTasks[idx].lastRunAt = startedAt
            saveScheduledTasks()
        }
        guard let sessionKey = await launchAgentScheduledRun(task, agentId: agent.id) else {
            recordScheduledTaskRun(ScheduledTaskRun(
                taskId: task.id, projectId: agent.subagentProjectId, trigger: trigger, status: .failed,
                startedAt: startedAt, finishedAt: .now,
                errorMessage: String(localized: "The agent's subagent couldn't start.")
            ))
            return nil
        }
        let run = ScheduledTaskRun(
            taskId: task.id, projectId: agent.subagentProjectId, sessionKey: sessionKey,
            trigger: trigger, startedAt: startedAt
        )
        recordScheduledTaskRun(run)
        Task { [weak self] in
            await self?.finishScheduledTaskRun(id: run.id, sessionKey: sessionKey)
        }
        if task.notification != .none {
            scheduledRunNotificationSessions[sessionKey] = task.notification
        }
        if task.notification == .completionReport {
            Task { [weak self] in
                await self?.sendScheduledTaskCompletionReport(task, sessionKey: sessionKey, startedAt: startedAt)
            }
        }
        return sessionKey
    }

    /// The notification setting of the scheduled run behind any of
    /// `sessionKeys`, matching across the CLI session rename.
    func scheduledRunNotification(forSessions sessionKeys: Set<String>) -> ScheduledTaskNotification? {
        let resolved = Set(sessionKeys.map(resolveCurrentSessionId))
        return scheduledRunNotificationSessions.first { key, _ in
            sessionKeys.contains(key) || resolved.contains(resolveCurrentSessionId(key))
        }?.value
    }

    /// Waits for the run to end, then emails its final message as the
    /// completion report — unless the run already sent a notification.
    private func sendScheduledTaskCompletionReport(_ task: ScheduledTask, sessionKey: String, startedAt: Date) async {
        let sessionKeys = notificationSessionKeys(sessionKey)
        await waitForSessionsToFinish(sessionKeys)
        let resolved = resolveCurrentSessionId(sessionKey)
        let finalMessage = sessionStates[resolved]?.messages
            .last { $0.role == .assistant && !$0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }?
            .content
        let report = task.completionReport(finalMessage: finalMessage)

        guard isSignedIn else {
            await recordNotification(NotificationRecord(
                source: .scheduledTask, status: .failed, subject: report.subject,
                projectId: task.projectId, sessionKey: sessionKey,
                errorMessage: String(localized: "Sign in to Flowcy to send notifications.")
            ))
            return
        }
        if await notificationStore.hasSent(fromSessions: sessionKeys, since: startedAt) {
            await recordNotification(NotificationRecord(
                source: .scheduledTask, status: .skipped, subject: report.subject,
                projectId: task.projectId, sessionKey: sessionKey,
                reason: String(localized: "The agent run already sent a notification.")
            ))
            return
        }
        let base = task.projectId
            .flatMap { id in projects.first(where: { $0.id == id }) }
            .map { URL(fileURLWithPath: $0.path, isDirectory: true) }
            ?? FileManager.default.homeDirectoryForCurrentUser
        await sendNotification(
            subject: report.subject,
            body: report.body,
            format: .markdown,
            imageBaseURL: base,
            recipient: briefingNotificationSettings.recipient,
            source: .scheduledTask,
            projectId: task.projectId,
            sessionKey: sessionKey,
            reason: String(localized: "Completion report for the scheduled task.")
        )
    }

    // MARK: - Run History

    /// Runs of the task `taskId`, newest first.
    func scheduledTaskRuns(for taskId: UUID) -> [ScheduledTaskRun] {
        scheduledTaskRuns.filter { $0.taskId == taskId }
    }

    /// Whether a run of the task `taskId` is still in flight.
    func isScheduledTaskRunning(_ taskId: UUID) -> Bool {
        scheduledTaskRuns.contains { $0.taskId == taskId && $0.status == .running }
    }

    /// The live session id of `run`'s thread, following CLI session renames.
    func resolvedSessionKey(for run: ScheduledTaskRun) -> String? {
        run.sessionKey.map(resolveCurrentSessionId)
    }

    /// The messages of `run`'s thread: live from memory when loaded, else
    /// read from disk. `nil` when the thread no longer exists.
    func scheduledTaskRunMessages(_ run: ScheduledTaskRun) async -> [ChatMessage]? {
        guard let sessionId = resolvedSessionKey(for: run) else { return nil }
        if let messages = sessionStates[sessionId]?.messages, !messages.isEmpty {
            return messages
        }
        let project = sessionProject(id: run.projectId ?? Project.globalChatID) ?? globalChatProject
        let summary = summaryFor(sessionId: sessionId, projectId: project.id)
        guard let session = await persistence.loadFullSession(summary: summary, cwd: project.path) else {
            return nil
        }
        return cleanLoadedMessages(session.messages)
    }

    /// Whether the agent in `run`'s thread is responding right now, whether
    /// to the scheduled prompt or a follow-up.
    func isScheduledTaskRunStreaming(_ run: ScheduledTaskRun) -> Bool {
        guard let sessionId = resolvedSessionKey(for: run) else { return false }
        return sessionStates[sessionId]?.isStreaming == true
    }

    /// Continues `run`'s thread with `text`, so the user can chat with the
    /// agent about the run. Returns whether the message was sent.
    func sendScheduledTaskRunFollowUp(_ run: ScheduledTaskRun, text: String) async -> Bool {
        let prompt = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty,
              let sessionId = resolvedSessionKey(for: run),
              !isScheduledTaskRunStreaming(run)
        else { return false }

        // The send saves the thread from its in-memory messages, so a thread
        // not opened this launch must be hydrated first or its history would
        // be written back as just the follow-up.
        if sessionStates[sessionId]?.messages.isEmpty ?? true,
           let history = await scheduledTaskRunMessages(run), !history.isEmpty {
            updateState(sessionId) { $0.messages = history }
        }

        do {
            _ = try await sendCrossProject(
                projectId: run.projectId,
                threadId: sessionId,
                prompt: prompt,
                displayText: prompt,
                waitForResponse: false
            )
            return true
        } catch {
            logger.error("[Scheduled] follow-up failed for run \(run.id.uuidString, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    private func recordScheduledTaskRun(_ run: ScheduledTaskRun) {
        scheduledTaskRuns.insert(run, at: 0)
        scheduledTaskRuns = ScheduledTaskRun.pruned(scheduledTaskRuns)
        saveScheduledTaskRuns()
    }

    /// Waits for the run's thread to stop streaming, then stores how it
    /// ended along with its final message.
    private func finishScheduledTaskRun(id: UUID, sessionKey: String) async {
        // Let the first turn start streaming before polling.
        try? await Task.sleep(for: .seconds(2))
        while sessionStates[resolveCurrentSessionId(sessionKey)]?.isStreaming == true {
            try? await Task.sleep(for: .seconds(3))
        }
        let resolved = resolveCurrentSessionId(sessionKey)
        let messages = sessionStates[resolved]?.messages ?? []
        let lastError = messages.last.flatMap { $0.isError ? $0.content : nil }
        let finalMessage = messages
            .last { $0.role == .assistant && !$0.isError && !$0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }?
            .content

        guard let idx = scheduledTaskRuns.firstIndex(where: { $0.id == id }) else { return }
        scheduledTaskRuns[idx].sessionKey = resolved
        scheduledTaskRuns[idx].finishedAt = .now
        scheduledTaskRuns[idx].summary = ScheduledTaskRun.makeSummary(finalMessage)
        if let lastError {
            scheduledTaskRuns[idx].status = .failed
            scheduledTaskRuns[idx].errorMessage = ScheduledTaskRun.makeSummary(lastError)
        } else {
            scheduledTaskRuns[idx].status = .succeeded
        }
        saveScheduledTaskRuns()
    }

    private func saveScheduledTaskRuns() {
        let runs = scheduledTaskRuns
        Task { [persistence, logger] in
            do {
                try await persistence.saveScheduledTaskRuns(runs)
            } catch {
                logger.error("Failed to save scheduled task runs: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Agent Proposals

    /// Queues `proposal` for the user to confirm and waits for their decision.
    /// Returns the task as added (possibly edited by the user), or `nil` when
    /// they cancel or the waiting call is cancelled.
    func confirmScheduledTaskProposal(_ proposal: ScheduledTask) async -> ScheduledTask? {
        let id = proposal.id
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                scheduledTaskProposalContinuations[id] = continuation
                scheduledTaskProposals.append(proposal)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.resolveScheduledTaskProposal(id: id, with: nil)
            }
        }
    }

    /// Settles the proposal `id`: adds `task` when non-nil and resumes the
    /// waiting tool call. A no-op for proposals already settled, so the sheet
    /// can resolve on both its buttons and its disappearance.
    func resolveScheduledTaskProposal(id: UUID, with task: ScheduledTask?) {
        guard let continuation = scheduledTaskProposalContinuations.removeValue(forKey: id) else { return }
        scheduledTaskProposals.removeAll { $0.id == id }
        if let task {
            upsertScheduledTask(task)
        }
        continuation.resume(returning: task)
    }

    private func enqueueScheduledTaskSave() -> Task<Void, Error> {
        let previous = scheduledTaskPersistenceTask
        let tasks = scheduledTasks
        let next = Task { [persistence] in
            _ = try? await previous?.value
            try await persistence.saveScheduledTasks(tasks)
        }
        scheduledTaskPersistenceTask = next
        return next
    }

    func persistScheduledTasks() async throws {
        try await enqueueScheduledTaskSave().value
    }

    private func saveScheduledTasks() {
        scheduleAgentHubBroadcast()
        let saved = enqueueScheduledTaskSave()
        Task { [logger] in
            do {
                try await saved.value
            } catch {
                logger.error("Failed to save scheduled tasks: \(error.localizedDescription)")
            }
        }
    }
}
