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

    /// Refuses a call the session's role doesn't allow, whatever the client was
    /// offered when it started.
    func checkToolRole(_ name: String, sessionKey: String) throws {
        if let reason = AgentToolRoles.denial(of: name, role: agentToolRole(forSession: sessionKey)) {
            throw IDEToolError.notSupported(reason)
        }
    }

    /// The limits a provider applies to its own tools for this turn.
    func backendToolPolicy(role: AgentToolRole, provider: AgentProvider, records: [MCPServerRecord]) -> BackendToolPolicy {
        guard role == .helper || role == .teammate else { return BackendToolPolicy(role: role) }
        let withheld = records.flatMap { record in
            record.toolsWithheldFromHelpers.map { provider == .localAgent ? $0 : "mcp__\(record.name)__\($0)" }
        }
        return BackendToolPolicy(role: role, disallowedTools: withheld)
    }

    /// The agent tools of a turn, for a model running in this process. Local models
    /// get this short list rather than everything RxCode offers.
    func inProcessAgentTools(sessionKey: String, role: AgentToolRole) -> BackendSendRequest.InProcessTools {
        let lookups = ["ide__get_projects", "ide__get_threads", "ide__get_thread_messages", "ide__get_tasks"]
        var tools = agentMemoryDatabaseTools(forSession: sessionKey)
        if role != .direct {
            tools += agentHubTools(forSession: sessionKey) + voiceCallTools(forSession: sessionKey)
                + (role == .helper ? IDEToolRegistry.helperTools : IDEToolRegistry.allTools.filter { lookups.contains($0.name) })
        }
        return .init(tools: tools.filter { AgentToolRoles.denial(of: $0.name, role: role) == nil }) { [weak self] name, arguments in
            guard let self else { throw CancellationError() }
            return try await ideHandleToolCall(name: name, arguments: arguments, sessionKey: sessionKey)
        }
    }

    /// What an assigned turn needs to know, in whichever project its thread is.
    func assignmentPromptContext(turnID: UUID, provider: AgentProvider) -> String {
        guard let (job, delivery) = assignment(forTurn: turnID), job.isAssignment else { return "" }
        return AgentPromptBuilder.assignmentContext(
            agentName: agentProfile(id: job.agentId)?.displayName ?? "the main agent", job: job, delivery: delivery, provider: provider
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

    // MARK: Tools from the user's MCP servers

    /// Runs tools the user allowed the main agent. They are reached only through
    /// here, so what a tool is for is checked on every call and for every provider.
    func handleSuppliedTool(agent: AgentProfile, arguments: JSONValue, sessionKey: String) async throws -> JSONValue {
        let path = agentWorkingDirectory(agent)
        let servers = await mcp.serversSuppliedToMainAgent(projectPath: path)
        switch arguments["action"]?.stringValue {
        case "list":
            var listed: [JSONValue] = []
            for server in servers {
                do {
                    let tools = try await mcp.appConnection(for: server, projectPath: path).nativeToolDescriptors()
                    for tool in tools {
                        guard let name = tool["name"]?.stringValue, server.access(toTool: name).isOfferedToMainAgent else { continue }
                        listed.append(.object([
                            "server": .string(server.name), "tool": .string(name),
                            "use": .string(server.access(toTool: name).rawValue),
                            "description": tool["description"] ?? .string(""),
                            "input_schema": tool["inputSchema"] ?? .object([:]),
                        ]))
                    }
                } catch {
                    listed.append(.object(["server": .string(server.name), "error": .string(error.localizedDescription)]))
                }
            }
            return jsonTextResult(.array(listed))
        case "call":
            let tool = arguments["tool"]?.stringValue ?? ""
            guard let server = servers.first(where: { $0.name == arguments["server"]?.stringValue }) else {
                throw IDEToolError.invalidArguments("No such server. Call action=list first.")
            }
            let access = server.access(toTool: tool)
            guard access.isOfferedToMainAgent else {
                throw IDEToolError.notSupported("\(tool) belongs to helpers. Assign the work instead.")
            }
            let approvalID = arguments["approval_id"]?.stringValue
            let message = arguments["message"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let input = arguments["arguments"]?.objectValue ?? [:]
            // Connected first, so a server that is down doesn't use up the contact.
            let connection = try await mcp.appConnection(for: server, projectPath: path)
            guard try await connection.nativeToolDescriptors().contains(where: { $0["name"]?.stringValue == tool }) else {
                throw IDEToolError.invalidArguments("\(server.name) has no tool named \(tool).")
            }
            switch access {
            case .call:
                guard !message.isEmpty else {
                    throw IDEToolError.invalidArguments("message is required for calls: it is sent if the user can't be called now.")
                }
                switch await authorizeAgentCall(sessionKey: sessionKey, message: message, approvalID: approvalID) {
                case .allowed: break
                case .messaged(let note), .suppressed(let note): return textResult(note)
                }
            case .message:
                if let reason = claimAgentContact(sessionKey: sessionKey, approvalID: approvalID) { return textResult(reason) }
            case .information, .helperWork: break
            }
            return try await connection.callNativeTool(tool, arguments: input)
        default:
            throw IDEToolError.invalidArguments("action must be list or call.")
        }
    }
}
