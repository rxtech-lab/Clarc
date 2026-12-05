import Foundation
import os
import RxCodeCore
import RxCodeSync

// MARK: - Agents: what helpers tell their main agent, and who tells the user

extension AppState {
    /// How long the main agent has to pass on a pending approval.
    static let approvalRelayLimit: Duration = .seconds(60)

    // MARK: Reports

    /// Saves a helper's report against its assignment, then delivers it to the
    /// conversation that assigned the work. Nothing reaches the user from here.
    func report(_ report: AgentJob.Report, jobID: UUID) async {
        var isNew = false
        updateAgentJob(jobID, immediately: true) { isNew = $0.record(report) }
        guard isNew else { return }
        await deliverReport(report.id, jobID: jobID)
    }

    private func deliverReport(_ reportID: UUID, jobID: UUID) async {
        guard let job = agentJob(id: jobID) else { return }
        await deliverAgentNotice(to: job.agentId, preferredSession: job.parentSessionId) { [weak self] target in
            guard let self, let job = agentJob(id: jobID), let report = job.reports.first(where: { $0.id == reportID }),
                  !report.isDelivered, agentReportsInFlight.insert(reportID).inserted else { return nil }
            // Queued or sent before a quit could record it.
            if let target, threadStore.loadQueue(sessionKey: target).contains(where: { $0.id == reportID })
                || stateForSession(target).messages.contains(where: { $0.id == reportID }) {
                markReportDelivered(reportID, jobID: jobID)
                return nil
            }
            // Decided while it was waiting to go out.
            if let approvalID = report.approvalID, !job.approvals.contains(where: { $0.id == approvalID }) {
                markReportDelivered(reportID, jobID: jobID)
                return nil
            }
            return AgentNotice(
                text: job.reportText(report) + "\n" + Self.reportGuidance(report),
                displayText: String(localized: "↩︎ “\(job.displayTitle)”: \(Self.reportLabel(report.kind))"),
                id: reportID,
                onFinished: { [weak self] accepted in
                    self?.agentReportsInFlight.remove(reportID)
                    if accepted { self?.markReportDelivered(reportID, jobID: jobID) }
                }
            )
        }
    }

    private static func reportLabel(_ kind: AgentJob.Report.Kind) -> String {
        switch kind {
        case .update: String(localized: "update")
        case .question: String(localized: "needs your answer")
        case .approval: String(localized: "needs your approval")
        case .result: String(localized: "finished")
        case .failure: String(localized: "failed")
        }
    }

    private static func reportGuidance(_ report: AgentJob.Report) -> String {
        switch report.kind {
        case .question where report.approvalID == nil:
            "Answer it yourself with job_id when you can. Ask the user only for what you don't know."
        case .approval, .question:
            approvalGuidance
        case .update, .result, .failure:
            "Decide whether the user needs to know. Routine news needs no contact: reply with exactly \"\(AgentPromptBuilder.noReply)\". Otherwise send one message, or call if it is urgent."
        }
    }

    private func markReportDelivered(_ reportID: UUID, jobID: UUID) {
        agentReportsInFlight.remove(reportID)
        updateAgentJob(jobID, immediately: true) { job in
            guard let index = job.reports.firstIndex(where: { $0.id == reportID }) else { return }
            job.reports[index].isDelivered = true
        }
    }

    /// Reports the last session saved but never handed over.
    func deliverPendingReports() async {
        for job in agentJobs {
            for report in job.undeliveredReports { await deliverReport(report.id, jobID: job.id) }
        }
    }

    // MARK: Approvals

    /// The main agent conversation that shows a prompt raised in `sessionKey`,
    /// when that thread is one of an agent's subagents. `nil` for every other
    /// thread, including the agent's own conversations.
    func helperPromptRelay(forSession sessionKey: String?) -> (agentID: UUID, job: AgentJob?, conversation: String)? {
        guard let sessionKey, !sessionKey.hasPrefix("pet-") else { return nil }
        let resolved = resolveCurrentSessionId(sessionKey)
        let job = activeAssignment(forSession: resolved).map(\.job).flatMap { $0.isAssignment ? $0 : nil }
            ?? agentJobs
                .filter { $0.isAssignment && $0.sessionKey.map(resolveCurrentSessionId) == resolved }
                .max { $0.createdAt < $1.createdAt }
        let agentID: UUID
        if let job {
            agentID = job.agentId
        } else if let context = agentContext(forSession: sessionKey), context.role == .subagent {
            agentID = context.agent.id
        } else {
            return nil
        }
        guard !agentsBeingDeleted.contains(agentID),
              let conversation = agentNoticeDestination(agentID, preferred: job?.parentSessionId),
              conversation != resolved else { return nil }
        return (agentID, job, conversation)
    }

    /// The subagent thread a relayed prompt came from, named for its card.
    func helperPromptSourceTitle(forSession sessionKey: String?) -> String? {
        guard let sessionKey, let relay = helperPromptRelay(forSession: sessionKey) else { return nil }
        let threadID = resolveCurrentSessionId(sessionKey)
        return relay.job?.displayTitle
            ?? allSessionSummaries.first { $0.id == threadID }?.title
            ?? String(localized: "Subagent")
    }

    /// Passes a prompt raised by a subagent thread to its main agent; its card
    /// already shows in that agent's conversation. `true` when RxCode took over
    /// alerting the user, as for an assigned turn, which also shows in
    /// Subagents. `false` when the prompt notifies the user as usual.
    func assignmentNeedsUser(promptID: String, sessionKey: String?, title: String, isQuestion: Bool) -> Bool {
        guard let sessionKey else { return false }
        guard let (job, delivery) = activeAssignment(forSession: sessionKey), job.isAssignment else {
            relayHelperPrompt(promptID: promptID, sessionKey: sessionKey, title: title, isQuestion: isQuestion)
            return false
        }
        guard !job.approvals.contains(where: { $0.id == promptID }) else { return true }
        updateAgentJob(job.id, immediately: true) { job in
            job.approvals.append(AgentJob.Approval(id: promptID, title: title, isQuestion: isQuestion))
        }
        let pending = AgentJob.Report(
            kind: isQuestion ? .question : .approval,
            text: isQuestion ? "The helper asked the user a question." : "The helper wants to use \(title).",
            deliveryID: delivery.id, approvalID: promptID
        )
        Task { await report(pending, jobID: job.id) }
        agentApprovalTimers[promptID] = agentIntakeClock.schedule(at: agentIntakeClock.now + Self.approvalRelayLimit) { [weak self] in
            self?.sendUnrelayedApproval(promptID, jobID: job.id)
        }
        return true
    }

    /// Tells the main agent about a prompt from a subagent turn that isn't part
    /// of an assignment, such as one the user started in the helper's thread.
    /// The user is still notified as usual, since no fallback alert follows.
    private func relayHelperPrompt(promptID: String, sessionKey: String, title: String, isQuestion: Bool) {
        guard let relay = helperPromptRelay(forSession: sessionKey),
              relayedHelperPromptIDs.insert(promptID).inserted else { return }
        let threadID = resolveCurrentSessionId(sessionKey)
        let threadTitle = helperPromptSourceTitle(forSession: sessionKey) ?? String(localized: "Subagent")
        let asked = isQuestion
            ? "Your subagent “\(threadTitle)” asked the user a question."
            : "Your subagent “\(threadTitle)” wants to use \(title) and needs the user's approval."
        Task { [weak self] in
            await self?.deliverAgentNotice(to: relay.agentID, preferredSession: relay.conversation) { [weak self] _ in
                // Decided while it was waiting to go out.
                guard let self, mobilePendingRequests[promptID] != nil
                    || agentPrompts.confirmations.contains(where: { $0.id.uuidString == promptID }) else { return nil }
                return AgentNotice(
                    text: """
                    [RxCode] \(asked)
                    thread_id: \(threadID)
                    approval_id: \(promptID)
                    The card for it is shown in this conversation, and the user has been notified. Only the user can decide it; you can't approve it yourself. Unless the user needs more context to decide, reply with exactly "\(AgentPromptBuilder.noReply)".
                    """,
                    displayText: String(localized: "↩︎ “\(threadTitle)”: \(Self.reportLabel(isQuestion ? .question : .approval))")
                )
            }
        }
    }

    private static let approvalGuidance =
        "The card for it is shown in this conversation, so the user can decide here. Only the user can decide it; you can't approve it yourself. If they may be away, tell them now with a message or a call, passing the approval_id."

    /// The main agent hasn't passed the approval on, so RxCode does, once.
    private func sendUnrelayedApproval(_ approvalID: String, jobID: UUID) {
        agentApprovalTimers[approvalID] = nil
        guard let job = agentJob(id: jobID), let approval = job.approvals.first(where: { $0.id == approvalID }),
              approval.alertedAt == nil, let agent = agentProfile(id: job.agentId) else { return }
        markApprovalsAlerted([approvalID])
        notifyPhone(
            fromAgent: agent, title: job.displayTitle,
            message: approval.isQuestion
                ? String(localized: "“\(job.displayTitle)” has a question for you. Open it to answer.")
                : String(localized: "“\(job.displayTitle)” needs your approval to use \(approval.title). Open it to decide."),
            sessionId: job.sessionKey
        )
    }

    private func markApprovalsAlerted(_ ids: Set<String>) {
        for index in agentJobs.indices {
            for item in agentJobs[index].approvals.indices where ids.contains(agentJobs[index].approvals[item].id) {
                agentJobs[index].approvals[item].alertedAt = .now
            }
        }
        persistAgentHub(immediately: true)
    }

    /// The user decided, or the turn that asked is gone.
    func assignmentPromptsResolved(_ ids: Set<String>) {
        for id in ids { agentApprovalTimers.removeValue(forKey: id)?() }
        relayedHelperPromptIDs.subtract(ids)
        guard agentJobs.contains(where: { $0.approvals.contains { ids.contains($0.id) } }) else { return }
        for index in agentJobs.indices { agentJobs[index].approvals.removeAll { ids.contains($0.id) } }
        persistAgentHub(immediately: true)
    }

    // MARK: Contacting the user

    /// Claims the one contact a report allows, so a message, a call and RxCode's
    /// own fallback never tell the user the same thing twice. Returns why not.
    func claimAgentContact(sessionKey: String, approvalID: String?) -> String? {
        let turnID = (sessionStates[resolveCurrentSessionId(sessionKey)] ?? sessionStates[sessionKey])?.activeStreamId
        // The report's id is the id of the turn that reads it.
        let reported = agentJobs.flatMap(\.reports).filter { $0.id == turnID }.compactMap(\.approvalID)
        let related = Set(reported + [approvalID].compactMap(\.self))
        if !related.isEmpty {
            let pending = agentJobs.flatMap(\.approvals).filter { related.contains($0.id) }
            if pending.isEmpty { return "The user has already decided this. Nothing was sent." }
            if pending.allSatisfy({ $0.alertedAt != nil }) { return "The user has already been told about this approval. Nothing was sent." }
        }
        if let turnID, agentReportTurns.contains(turnID) || agentContactedTurns.contains(turnID) {
            guard agentContactedTurns.insert(turnID).inserted else { return "You already contacted the user about this. Nothing was sent." }
        }
        if !related.isEmpty { markApprovalsAlerted(related) }
        return nil
    }

    enum AgentCallPermission: Equatable {
        case allowed
        /// The message went out instead.
        case messaged(String)
        /// The user already knows.
        case suppressed(String)
    }

    /// The one gate every agent-placed call passes, with RxCode's own tool or a
    /// supplied one. Reads the calendar now, and sends `message` when the phone
    /// must not ring.
    func authorizeAgentCall(sessionKey: String, message: String, approvalID: String?) async -> AgentCallPermission {
        let availability = await calendarAvailability.current(at: .now)
        if let reason = claimAgentContact(sessionKey: sessionKey, approvalID: approvalID) { return .suppressed(reason) }
        let explanation: String
        switch availability {
        case .free: return .allowed
        case .busy(let until):
            let time = until.map { " until \($0.formatted(date: .omitted, time: .shortened))" } ?? ""
            explanation = "The user is busy\(time). Your message was sent instead of calling."
        case .unknown:
            explanation = "The user's availability couldn't be checked. Your message was sent instead of calling."
        }
        // Counts as this turn's contact, so it isn't followed by the same message.
        if let turnID = sessionStates[resolveCurrentSessionId(sessionKey)]?.activeStreamId { agentContactedTurns.insert(turnID) }
        sendInsteadOfCalling(message, sessionKey: sessionKey)
        return .messaged(explanation)
    }

    func sendInsteadOfCalling(_ message: String, sessionKey: String) {
        let sessionID = resolveCurrentSessionId(sessionKey)
        if let agent = agentContext(forSession: sessionKey)?.agent {
            notifyPhone(fromAgent: agent, title: nil, message: message, sessionId: sessionID)
            return
        }
        let summary = allSessionSummaries.first { $0.id == sessionID }
        MobileSyncService.shared.broadcastNotification(NotificationPayload(
            kind: .generic, title: String((summary?.title ?? String(localized: "Message")).prefix(120)), body: String(message.prefix(600)),
            sessionID: summary?.id, projectID: summary?.projectId
        ))
    }

    /// Whether a finished turn may post its usual completion alert. Assigned turns
    /// report to their main agent, and a turn reading such a report contacts the
    /// user only through its tools.
    func postsCompletionAlert(turnID: UUID?) -> Bool {
        guard let turnID else { return true }
        return assignment(forTurn: turnID) == nil && !agentReportTurns.contains(turnID)
    }
}
