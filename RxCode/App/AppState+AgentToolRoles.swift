import Foundation
import RxCodeCore

// MARK: - Agents: which tools a turn may use

extension AppState {
    /// The role of a session's turn. A turn RxCode started for an assignment is a
    /// helper's in any project; a turn the user starts in the same thread isn't.
    func agentToolRole(forSession sessionKey: String, turnID: UUID? = nil) -> AgentToolRole {
        let state = sessionStates[resolveCurrentSessionId(sessionKey)] ?? sessionStates[sessionKey]
        if let (job, _) = assignment(forTurn: turnID ?? state?.activeStreamId) {
            return job.kind == .collaboration ? .teammate : .helper
        }
        guard let owner = agentContext(forSession: sessionKey), owner.role == .conversation else { return .direct }
        let id = resolveCurrentSessionId(sessionKey)
        // The user talking in a teammate's reply thread runs it themselves.
        return allSessionSummaries.first { $0.id == id }?.threadLabel == AgentJob.collaborationThreadLabel ? .direct : .mainAgent
    }

    /// A scheduled run may call through its owner's conversation. The helper
    /// thread itself never acquires a phone grant.
    func scheduledCallSession(forSession key: String) -> String? {
        guard let (job, delivery) = activeAssignment(forSession: key),
              job.kind == .scheduled, job.status == .running, job.scheduleId != nil,
              delivery.kind == .assignment, delivery.state == .sending || delivery.state == .accepted,
              let worker = job.sessionKey, resolveCurrentSessionId(worker) == resolveCurrentSessionId(key),
              let agent = agentProfile(id: job.agentId), !agentsBeingDeleted.contains(agent.id),
              job.workerProjectId == agent.subagentProjectId else { return nil }
        return agentConversationSummary(agent)?.id
    }

    func toolDenial(_ name: String, role: AgentToolRole, sessionKey: String) -> String? {
        if role == .helper, name == IDEToolRegistry.callUserTool.name,
           scheduledCallSession(forSession: sessionKey) != nil { return nil }
        return AgentToolRoles.denial(of: name, role: role)
    }

    /// Refuses a call the session's role doesn't allow, whatever the client was
    /// offered when it started.
    func checkToolRole(_ name: String, sessionKey: String) throws {
        if let reason = toolDenial(name, role: agentToolRole(forSession: sessionKey), sessionKey: sessionKey) {
            throw IDEToolError.notSupported(reason)
        }
    }

    /// The agent tools of a turn, for a model running in this process. Local models
    /// get this short list rather than everything RxCode offers.
    func inProcessAgentTools(sessionKey: String, role: AgentToolRole, handler: (any IDEToolHandling)? = nil) async -> BackendSendRequest.InProcessTools {
        let lookups = ["ide__get_projects", "ide__get_threads", "ide__get_thread_messages", "ide__get_tasks"]
        var tools = agentMemoryDatabaseTools(forSession: sessionKey)
        if role != .mainAgent {
            tools += [IDEToolRegistry.listThreadTempFiles, IDEToolRegistry.cleanThreadTempFiles]
        }
        if role != .direct {
            tools += agentHubTools(forSession: sessionKey) + voiceCallTools(forSession: sessionKey)
                + (role == .helper ? IDEToolRegistry.helperTools : IDEToolRegistry.allTools.filter { lookups.contains($0.name) })
        }
        let managed = await managedMCPTools(sessionKey: sessionKey)
        return .init(tools: tools.filter { toolDenial($0.name, role: role, sessionKey: sessionKey) == nil } + managed) { [weak self] name, arguments in
            if let handler { return try await handler.ideHandleToolCall(name: name, arguments: arguments, sessionKey: sessionKey) }
            guard let self else { throw CancellationError() }
            return try await ideHandleToolCall(name: name, arguments: arguments, sessionKey: sessionKey)
        }
    }

    /// What an assigned turn needs to know, in whichever project its thread is.
    func assignmentPromptContext(turnID: UUID, provider: AgentProvider, sessionKey: String, hasIDETools: Bool) -> String {
        guard let (job, delivery) = assignment(forTurn: turnID), job.isAssignment else { return "" }
        return AgentPromptBuilder.assignmentContext(
            agentName: agentProfile(id: job.agentId)?.displayName ?? "the main agent", job: job, delivery: delivery, provider: provider,
            canCallPhone: hasIDETools && job.kind == .scheduled && !voiceCallTools(forSession: sessionKey).isEmpty
        )
    }

    // MARK: Helper tools

    func handleHelperTool(_ name: String, arguments: JSONValue, sessionKey: String) async throws -> JSONValue {
        guard let (job, delivery) = activeAssignment(forSession: sessionKey), job.isAssignment, job.status.isActive else {
            throw IDEToolError.notSupported("\(name) is only available while working on an assignment.")
        }
        if name == IDEToolRegistry.helperReportTool.name {
            let message = arguments["message"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !message.isEmpty else { throw IDEToolError.invalidArguments("message is required.") }
            let kind: AgentJob.Report.Kind = switch arguments["kind"]?.stringValue {
            case "question": .question
            case "failure": .failure
            case "update": .update
            default: throw IDEToolError.invalidArguments("kind must be update, question or failure.")
            }
            let item = AgentJob.Report(kind: kind, text: message, deliveryID: delivery.id)
            Task { await report(item, jobID: job.id) }
            return textResult("Told \(agentProfile(id: job.agentId)?.displayName ?? "the main agent"). An answer, if any, arrives in this thread.")
        }
        switch arguments["action"]?.stringValue {
        case "cancel":
            clearChecks(forAssignment: job.id)
            return textResult("Cleared the later checks of this assignment.")
        case "schedule":
            let date: Date
            if let at = arguments["at"]?.stringValue, !at.isEmpty {
                guard let parsed = Self.parseISODate(at) else { throw IDEToolError.invalidArguments("at must be an ISO 8601 date-time.") }
                date = parsed
            } else if let minutes = arguments["in_minutes"]?.numberValue, minutes.isFinite, minutes >= 1 {
                date = .now.addingTimeInterval(min(minutes, 60 * 24 * 90) * 60)
            } else {
                throw IDEToolError.invalidArguments("Pass in_minutes (at least 1) or at.")
            }
            guard date > .now else { throw IDEToolError.invalidArguments("The check must be in the future.") }
            let reason = arguments["reason"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !reason.isEmpty else { throw IDEToolError.invalidArguments("reason is required.") }
            let task = try scheduleCheck(jobID: job.id, at: date, reason: reason, prompt: arguments["prompt"]?.stringValue ?? "")
            return jsonTextResult(.object([
                "check_id": .string(task.id.uuidString),
                "at": .string(ISO8601DateFormatter().string(from: date)),
                "note": .string("You will be woken in this thread. Finish your turn now."),
            ]))
        default:
            throw IDEToolError.invalidArguments("action must be schedule or cancel.")
        }
    }
}
