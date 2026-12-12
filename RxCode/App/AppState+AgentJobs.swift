import Foundation
import os
import RxCodeCore

// MARK: - Agents: subagents, background tasks and their reports

extension AppState {
    /// Longest a subagent may run before it is stopped.
    static let agentSubagentTimeout: Duration = .seconds(4 * 3600)

    func agentJob(id: UUID) -> AgentJob? {
        agentJobs.first { $0.id == id }
    }

    func agentJobs(for agentId: UUID) -> [AgentJob] {
        agentJobs.filter { $0.projectGroupID == nil && $0.agentId == agentId }.sorted { $0.createdAt > $1.createdAt }
    }

    // MARK: Teammate requests

    /// Waits for a teammate's reply thread to stop streaming, then records how it
    /// ended and reports to the agent that asked. Assignments are followed turn by
    /// turn instead; see `assignmentTurnEnded`.
    func monitorSubagentJob(_ jobId: UUID) async {
        guard let job = agentJob(id: jobId), job.status == .running, let sessionKey = job.sessionKey else { return }
        let deadline = ContinuousClock.now + Self.agentSubagentTimeout
        // Let the first turn start streaming before polling.
        try? await Task.sleep(for: .seconds(2))
        while sessionStates[resolveCurrentSessionId(sessionKey)]?.isStreaming == true {
            if Task.isCancelled || ContinuousClock.now >= deadline { break }
            try? await Task.sleep(for: .seconds(2))
        }
        guard agentJob(id: jobId)?.status == .running else { return }
        if Task.isCancelled || ContinuousClock.now >= deadline {
            await stopAgentThread(sessionKey)
            let reason = Task.isCancelled
                ? String(localized: "The job was cancelled.")
                : String(localized: "The subagent ran longer than the time limit and was stopped.")
            await finishAgentJob(jobId, status: Task.isCancelled ? .cancelled : .failed, summary: nil, error: reason)
            return
        }
        let resolved = resolveCurrentSessionId(sessionKey)
        updateAgentJob(jobId) { $0.sessionKey = resolved }
        let messages = await agentThreadMessages(resolved)
        let lastError = messages.last.flatMap { $0.isError ? $0.content : nil }
        let finalMessage = messages
            .last { $0.role == .assistant && !$0.isError && !$0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }?
            .content
        if let lastError {
            await finishAgentJob(jobId, status: .failed, summary: finalMessage, error: lastError)
        } else {
            await finishAgentJob(jobId, status: .succeeded, summary: finalMessage, error: nil)
        }
    }

    /// The thread's messages: live when loaded, else from disk.
    func agentThreadMessages(_ sessionId: String) async -> [ChatMessage] {
        if let messages = sessionStates[sessionId]?.messages, !messages.isEmpty { return messages }
        guard let summary = allSessionSummaries.first(where: { $0.id == sessionId }),
              let project = sessionProject(id: summary.projectId),
              let session = await persistence.loadFullSession(summary: summary, cwd: project.path) else { return [] }
        return cleanLoadedMessages(session.messages)
    }

    func stopAgentThread(_ sessionKey: String) async {
        let sessionId = resolveCurrentSessionId(sessionKey)
        guard sessionStates[sessionId]?.isStreaming == true else { return }
        let window = WindowState()
        window.currentSessionId = sessionId
        if let summary = allSessionSummaries.first(where: { $0.id == sessionId }) {
            window.selectedProject = sessionProject(id: summary.projectId)
        }
        await cancelStreaming(in: window)
        broadcastMobileSessionStatus(sessionID: sessionId)
    }

    // MARK: Background shell tasks

    @discardableResult
    func startBackgroundShellTask(
        agentId: UUID,
        title: String,
        command: String,
        workingDirectory: String?,
        timeout: Duration,
        parentSessionId: String?,
        parentJobId: UUID? = nil
    ) async throws -> AgentJob {
        guard let agent = agentProfile(id: agentId) else { throw AgentHubError.unknownAgent }
        try await ensureAgentWorkingDirectory(agent)
        let worker = parentJobId.flatMap(agentJob(id:))?.sessionKey.map(resolveCurrentSessionId)
        let summary = worker.flatMap { id in allSessionSummaries.first { $0.id == id } }
        let threadFolder = summary?.worktreePath ?? summary.flatMap { sessionProject(id: $0.projectId)?.path }
        let folder = workingDirectory.map { ($0 as NSString).expandingTildeInPath } ?? threadFolder ?? agentWorkingDirectory(agent)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw IDEToolError.invalidArguments("working_directory does not exist: \(folder)")
        }
        var job = AgentJob(
            agentId: agentId, kind: .shell, title: title, prompt: command, status: .running,
            parentSessionId: parentSessionId.map(resolveCurrentSessionId), workingDirectory: folder, startedAt: .now
        )
        job.parentJobId = parentJobId
        recordAgentJob(job)
        let run = BackgroundShellRun(command: command, workingDirectory: folder, timeout: timeout)
        agentShellRuns[job.id] = run
        agentJobTasks[job.id] = Task { [weak self] in
            let timeoutTask = run.startTimeout()
            let outcome = await run.run()
            timeoutTask.cancel()
            guard let self else { return }
            agentShellRuns.removeValue(forKey: job.id)
            guard agentJob(id: job.id)?.status == .running else { return }
            let status: AgentJob.Status
            let error: String?
            if outcome.cancelled {
                status = .cancelled
                error = String(localized: "The task was cancelled.")
            } else if outcome.timedOut {
                status = .failed
                error = String(localized: "The command ran longer than its time limit and was stopped.")
            } else if outcome.exitCode == 0 {
                status = .succeeded
                error = nil
            } else {
                status = .failed
                error = String(localized: "The command exited with status \(outcome.exitCode).")
            }
            await finishAgentJob(job.id, status: status, summary: outcome.output, error: error, exitCode: outcome.exitCode)
        }
        return job
    }

    /// The live output of a running shell job.
    func agentShellOutput(_ jobId: UUID) -> String? {
        agentShellRuns[jobId]?.currentOutput()
    }

    // MARK: Ending jobs

    /// Moves an active job to its final status. The check and the write happen
    /// without suspending, so when several outcomes compete exactly one caller
    /// gets the job back; only that caller may publish or report it.
    private func settleAgentJob(
        _ jobId: UUID, status: AgentJob.Status, summary: String?, error: String?, exitCode: Int32? = nil
    ) -> AgentJob? {
        guard let index = agentJobs.firstIndex(where: { $0.id == jobId }), agentJobs[index].status.isActive else { return nil }
        agentJobs[index].finish(status, summary: summary, error: error)
        if let exitCode { agentJobs[index].exitCode = exitCode }
        let job = agentJobs[index]
        // Saved at once: a quit before the report goes out must not lose the outcome.
        persistAgentHub(immediately: true)
        logger.info("[Agents] job=\(jobId.uuidString, privacy: .public) finished status=\(status.rawValue, privacy: .public)")
        return job
    }

    /// Records how a job ended and tells its agent, through the event batch when
    /// it follows job outcomes. Without that, a cancellation is silent.
    func finishAgentJob(
        _ jobId: UUID, status: AgentJob.Status, summary: String?, error: String?, exitCode: Int32? = nil
    ) async {
        guard let job = settleAgentJob(jobId, status: status, summary: summary, error: error, exitCode: exitCode) else { return }
        agentJobTasks.removeValue(forKey: jobId)
        await closeAssignment(job)
        if job.projectGroupID != nil {
            closePendingReports(forJob: job.id)
            markAgentJobsReported([job.id])
            return
        }
        // A helper's own command is news for that helper, not the main agent.
        if let parent = job.parentJobId {
            markAgentJobsReported([jobId])
            if status != .cancelled, agentJob(id: parent)?.status.isActive == true {
                _ = try? continueAssignment(parent, text: job.completionDetails, kind: .check, deliveryID: job.id)
            }
            return
        }
        if publishJobOutcome(job) {
            // The hook batch owns delivery; keep the closing report closed unless the hook drops it.
            updateAgentJob(jobId, immediately: true) { current in
                for index in current.reports.indices
                where current.reports[index].kind == .result || current.reports[index].kind == .failure {
                    current.reports[index].isClosed = true
                    current.reports[index].isDelivered = true
                }
            }
            return
        }
        if status == .cancelled {
            closePendingReports(forJob: jobId)
            markAgentJobsReported([jobId])
        } else {
            await reportAgentJob(job)
        }
    }

    /// Stops a queued or running job. Only an agent that follows job outcomes
    /// is told about it.
    func cancelAgentJob(_ jobId: UUID, reason: String? = nil) async {
        guard let current = agentJob(id: jobId),
              let job = settleAgentJob(
                  jobId, status: .cancelled, summary: current.resultSummary,
                  error: reason ?? String(localized: "Cancelled.")
              ) else { return }
        // The outcome is recorded, so what the child reports while stopping is ignored.
        let shellRun = agentShellRuns[jobId]
        let task = agentJobTasks.removeValue(forKey: jobId)
        closePendingReports(forJob: jobId)
        if job.projectGroupID != nil || job.parentJobId != nil || !publishJobOutcome(job) { markAgentJobsReported([jobId]) }
        shellRun?.cancel()
        if job.isAssignment {
            await closeAssignment(job)
        } else {
            task?.cancel()
            if let sessionKey = job.sessionKey { await stopAgentThread(sessionKey) }
        }
        scheduleAgentHubBroadcast()
    }

    /// Nothing more is owed to a job that ended: no later checks, queued messages
    /// or background commands.
    private func closeAssignment(_ job: AgentJob) async {
        guard job.isAssignment else { return }
        clearChecks(forAssignment: job.id)
        await withdrawAssignment(job)
        for child in agentJobs where child.parentJobId == job.id && child.status.isActive {
            await cancelAgentJob(child.id)
        }
    }

    /// Closes any pending reports on a cancelled job so late results can never deliver.
    func closePendingReports(forJob jobID: UUID) {
        updateAgentJob(jobID, immediately: true) { job in
            for index in job.reports.indices where job.reports[index].isPendingDelivery {
                agentReportsInFlight.remove(job.reports[index].id)
                job.reports[index].isClosed = true
                job.reports[index].isDelivered = true
            }
        }
    }

    /// Tells the agent how a job ended in its originating conversation by reusing
    /// (or persisting once) its saved closing `AgentJob.Report`.
    func reportAgentJob(_ job: AgentJob) async {
        guard job.projectGroupID == nil else { return }
        let current = agentJob(id: job.id) ?? job
        guard current.status != .cancelled else {
            closePendingReports(forJob: current.id)
            markAgentJobsReported([current.id])
            return
        }
        let reportID: UUID
        if let existing = current.closingReport {
            reportID = existing.id
        } else {
            let kind: AgentJob.Report.Kind = current.status == .succeeded ? .result : .failure
            let text = [current.resultSummary, current.errorMessage]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            let created = AgentJob.Report(kind: kind, text: text)
            updateAgentJob(current.id, immediately: true) { $0.record(created) }
            reportID = created.id
        }
        await deliverReport(reportID, jobID: current.id)
    }

    // MARK: Schedules

    /// Starts one run of an agent's schedule as a helper in a new thread. Returns
    /// that thread, or `nil` when it could not start.
    func launchAgentScheduledRun(_ task: ScheduledTask, agentId: UUID) async -> String? {
        guard let agent = agentProfile(id: agentId) else { return nil }
        var job = AgentJob(
            agentId: agentId, kind: .scheduled, title: task.name, prompt: task.runPrompt,
            scheduleId: task.id, agent: task.agent
        )
        job.workerProjectId = agent.subagentProjectId
        let delivery = AgentJob.Delivery(kind: .assignment, text: task.runPrompt)
        job.record(delivery)
        recordAgentJob(job)
        startDispatch(delivery.id, jobID: job.id)
        await agentJobTasks[job.id]?.value
        guard let launched = agentJob(id: job.id), launched.deliveries.first?.state != .failed else { return nil }
        return launched.sessionKey
    }
}
