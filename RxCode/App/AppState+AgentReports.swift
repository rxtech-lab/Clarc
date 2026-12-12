import Foundation
import os
import RxCodeCore
import RxCodeSync

// MARK: - Agents: what helpers tell their main agent, and who tells the user

extension AppState {
    /// How long the main agent has to pass on a pending approval.
    static let approvalRelayLimit: Duration = .seconds(60)

    func threadDeepLink(for sessionKey: String) -> ThreadDeepLink? {
        let id = resolveCurrentSessionId(sessionKey)
        guard let projectID = allSessionSummaries.first(where: { $0.id == id })?.projectId
            ?? agentSessionOwners[id] ?? agentSessionOwners[sessionKey] else { return nil }
        return ThreadDeepLink(sessionID: id, projectID: projectID)
    }

    // MARK: Reports

    /// Saves a helper's report against its assignment, then delivers it to the
    /// conversation that assigned the work. Late reports for cancelled jobs are ignored.
    func report(_ report: AgentJob.Report, jobID: UUID) async {
        guard let existing = agentJob(id: jobID), existing.status != .cancelled else { return }
        var isNew = false
        updateAgentJob(jobID, immediately: true) { isNew = $0.record(report) }
        guard isNew else { return }
        await deliverReport(report.id, jobID: jobID)
    }

    func deliverReport(_ reportID: UUID, jobID: UUID) async {
        guard let job = agentJob(id: jobID) else { return }
        if job.status == .cancelled {
            markReportClosed(reportID, jobID: jobID)
            return
        }
        await deliverAgentNotice(
            to: job.agentId,
            preferredSession: job.parentSessionId,
            onDeletedOrigin: { [weak self] in
                self?.markReportClosed(reportID, jobID: jobID)
            }
        ) { [weak self] target in
            guard let self, let job = agentJob(id: jobID),
                  job.status != .cancelled,
                  let report = job.reports.first(where: { $0.id == reportID }),
                  report.isPendingDelivery,
                  agentReportsInFlight.insert(reportID).inserted else { return nil }
            let isClosingReport = report.kind == .result || report.kind == .failure
            // Already saved a visible reply for this report (e.g. crash after save, before ack).
            if let target, stateForSession(target).messages.contains(where: {
                $0.id == report.replyMessageID && !$0.isError
            }) {
                markReportReplySaved(reportID, jobID: jobID)
                return nil
            }
            // Still waiting in the thread's queue; mark accepted (not reply-saved) and let the queue run it.
            if let target, threadStore.loadQueue(sessionKey: target).contains(where: {
                $0.id == reportID || (isClosingReport && $0.reportedJobIDs?.contains(jobID) == true)
            }) {
                markReportAccepted(reportID, jobID: jobID)
                return nil
            }
            // Decided while it was waiting to go out.
            if let approvalID = report.approvalID, !job.approvals.contains(where: { $0.id == approvalID }) {
                markReportClosed(reportID, jobID: jobID)
                return nil
            }
            let threadLink = job.sessionKey.flatMap { threadDeepLink(for: $0) }
            let noticeText: String
            let displayText: String
            if isClosingReport && !job.isAssignment {
                noticeText = job.completionReport
                displayText = job.kind == .collaboration
                    ? String(localized: "↩︎ \(job.targetAgentName ?? "Teammate") replied to “\(job.displayTitle)” (\(job.status.rawValue))")
                    : String(localized: "↩︎ \(job.kind == .shell ? "Background task" : "Subagent") “\(job.displayTitle)” \(job.status.rawValue)")
            } else {
                let guidance = isClosingReport && job.kind == .scheduled && job.deliveries.contains { $0.callAttemptedAt != nil }
                    ? "This run already attempted the requested call. Do not redial or repeat its fallback message. If nothing else needs attention, reply with exactly \(AgentPromptBuilder.noReply)."
                    : Self.reportGuidance(report)
                noticeText = job.reportText(report) + "\n" + guidance
                displayText = String(localized: "↩︎ “\(job.displayTitle)”: \(Self.reportLabel(report.kind))")
            }
            return AgentNotice(
                text: noticeText + (threadLink.map { "\nthread_url: \($0.url.absoluteString)" } ?? ""),
                displayText: displayText,
                jobIDs: isClosingReport ? [jobID] : [],
                id: reportID,
                replyMessageID: report.replyMessageID,
                onFinished: { [weak self] accepted in
                    self?.agentReportsInFlight.remove(reportID)
                    if accepted { self?.markReportAccepted(reportID, jobID: jobID) }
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
        case .update:
            "Avoid repeating unchanged status updates. If there is no meaningful change, reply with exactly \"\(AgentPromptBuilder.noReply)\". Otherwise give one concise update."
        case .result:
            "Follow through in this originating chat with the result if it answers the user's request. For purely routine background work that needs no contact, reply with exactly \"\(AgentPromptBuilder.noReply)\"."
        case .failure:
            "Explain the specific blocker and what the user needs to do next in this originating chat. Only reply with \"\(AgentPromptBuilder.noReply)\" if the failure is already resolved or superseded."
        }
    }

    /// Looks up the owning job and report for a turn whose `streamId == report.id`.
    func agentReport(id reportID: UUID) -> (jobID: UUID, report: AgentJob.Report)? {
        for job in agentJobs {
            if let report = job.reports.first(where: { $0.id == reportID }) {
                return (job.id, report)
            }
        }
        return nil
    }

    /// Marks that the agent accepted/queued the report notice, while keeping
    /// `isReplySaved == false` until the visible reply is saved in the chat.
    func markReportAccepted(_ reportID: UUID, jobID: UUID) {
        agentReportsInFlight.remove(reportID)
        updateAgentJob(jobID, immediately: true) { job in
            guard let index = job.reports.firstIndex(where: { $0.id == reportID }) else { return }
            job.reports[index].isAccepted = true
            if job.reports[index].kind == .result || job.reports[index].kind == .failure {
                job.parentNotified = true
            }
        }
    }

    /// Marks that the visible reply for this report was saved (or cleanly completed with noReply).
    func markReportReplySaved(_ reportID: UUID, jobID: UUID) {
        agentReportsInFlight.remove(reportID)
        updateAgentJob(jobID, immediately: true) { job in
            guard let index = job.reports.firstIndex(where: { $0.id == reportID }) else { return }
            job.reports[index].isAccepted = true
            job.reports[index].isReplySaved = true
            job.reports[index].isDelivered = true
            if job.reports[index].kind == .result || job.reports[index].kind == .failure {
                job.parentNotified = true
            }
        }
    }

    /// Closes delivery permanently (originating thread deleted, job cancelled, or approval resolved).
    func markReportClosed(_ reportID: UUID, jobID: UUID) {
        agentReportsInFlight.remove(reportID)
        updateAgentJob(jobID, immediately: true) { job in
            guard let index = job.reports.firstIndex(where: { $0.id == reportID }) else { return }
            job.reports[index].isClosed = true
            job.reports[index].isDelivered = true
            if job.reports[index].kind == .result || job.reports[index].kind == .failure {
                job.parentNotified = true
            }
        }
    }

    /// Called when a report turn completes in `sessionKey`. Marks `isReplySaved`
    /// only after the visible reply is saved (or the turn succeeded cleanly with `noReply`).
    func settleReportTurn(_ turnID: UUID, sessionKey: String) {
        guard let (jobID, report) = agentReport(id: turnID), report.isPendingDelivery else { return }
        let resolved = resolveCurrentSessionId(sessionKey)
        let state = stateForSession(resolved)
        let savedVisibleReply = state.messages.contains { $0.id == report.replyMessageID && !$0.isError }
        if savedVisibleReply || state.lastTurnError == nil {
            markReportReplySaved(report.id, jobID: jobID)
        } else {
            // Turn errored/interrupted before saving a visible reply; keep delivery pending.
            agentReportsInFlight.remove(report.id)
            updateAgentJob(jobID, immediately: true) { job in
                if let index = job.reports.firstIndex(where: { $0.id == report.id }) {
                    job.reports[index].isAccepted = false
                }
                if report.kind == .result || report.kind == .failure {
                    job.parentNotified = false
                }
            }
        }
    }

    /// Reports the last session saved but never handed over.
    func deliverPendingReports() async {
        for job in agentJobs where job.projectGroupID == nil {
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
        if job.projectGroupID != nil { return false }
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
        let threadLink = threadDeepLink(for: sessionKey)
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
                    """ + (threadLink.map { "\nthread_url: \($0.url.absoluteString)" } ?? ""),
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

    /// Claim contact on the calling turn, but send any fallback to the
    /// conversation the user would have answered.
    func authorizeAgentCall(sessionKey: String, message: String, approvalID: String?,
                            availability: CallAvailability, destination: String) -> AgentCallPermission {
        if let reason = claimAgentContact(sessionKey: sessionKey, approvalID: approvalID) { return .suppressed(reason) }
        if let (job, delivery) = activeAssignment(forSession: sessionKey), job.kind == .scheduled {
            guard delivery.callAttemptedAt == nil else {
                return .suppressed("This scheduled run already attempted a call. Nothing was sent.")
            }
            updateAgentJob(job.id, immediately: true) { $0.updateDelivery(delivery.id) { $0.callAttemptedAt = .now } }
        }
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
        sendInsteadOfCalling(message, sessionKey: destination)
        return .messaged(explanation)
    }

    func sendInsteadOfCalling(_ message: String, sessionKey: String) {
        let sessionID = resolveCurrentSessionId(sessionKey)
        if let agent = agentContext(forSession: sessionKey)?.agent {
            notifyPhone(fromAgent: agent, title: nil, message: message, sessionId: sessionID)
            return
        }
        let summary = allSessionSummaries.first { $0.id == sessionID }
        postAgentMessageNotification(
            title: String((summary?.title ?? String(localized: "Message")).prefix(120)),
            body: String(message.prefix(600)),
            projectId: summary?.projectId,
            sessionId: summary?.id
        )
    }

    /// Whether a finished turn may post its usual completion alert. Assigned turns
    /// report to their main agent, and a turn reading such a report contacts the
    /// user only through its tools.
    func postsCompletionAlert(turnID: UUID?) -> Bool {
        guard let turnID else { return true }
        return assignment(forTurn: turnID) == nil && !agentReportTurns.contains(turnID)
    }
}
