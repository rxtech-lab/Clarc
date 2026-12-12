import Foundation
import RxCodeCore
import os

extension ACPService {
    // MARK: - Agent Requests (server-initiated)

    func handleAgentRequest(key: String, id: JSONValue, method: String, params: JSONValue) async {
        logger.info("[ACP] ⟵ agent-request \(method, privacy: .public) key=\(key, privacy: .public)")
        if let streamId = sessions[key]?.currentStreamId, textOnlyTurns.contains(streamId) {
            sendError(key: key, id: id, code: -32000, message: "Permission review only accepts a text response")
            stopPlainResponse(streamId: streamId)
            return
        }
        switch method {
        case "fs/read_text_file":
            await handleFsReadTextFile(key: key, id: id, params: params)
        case "fs/write_text_file":
            await handleFsWriteTextFile(key: key, id: id, params: params)
        case "session/request_permission":
            startPermissionRequest(key: key, id: id, params: params)
        default:
            logger.warning("[ACP] unsupported agent-request: \(method, privacy: .public)")
            sendError(key: key, id: id, code: -32601, message: "Method not supported: \(method)")
        }
    }

    func handleFsReadTextFile(key: String, id: JSONValue, params: JSONValue) async {
        guard let path = params.objectValue?["path"]?.stringValue else {
            sendError(key: key, id: id, code: -32602, message: "Missing path")
            return
        }
        do {
            let line = params.objectValue?["line"]?.intValue
            let limit = params.objectValue?["limit"]?.intValue
            let content = try Self.readTextFile(path: path, line: line, limit: limit)
            sendResult(key: key, id: id, result: .object(["content": .string(content)]))
        } catch {
            sendError(key: key, id: id, code: -32000, message: error.localizedDescription)
        }
    }

    func handleFsWriteTextFile(key: String, id: JSONValue, params: JSONValue) async {
        if sessions[key]?.isEphemeral == true {
            sendError(key: key, id: id, code: -32000, message: "Task suggestions cannot write files")
            return
        }
        guard let path = params.objectValue?["path"]?.stringValue,
              let content = params.objectValue?["content"]?.stringValue else {
            sendError(key: key, id: id, code: -32602, message: "Missing path or content")
            return
        }
        do {
            try Self.writeTextFile(path: path, content: content)
            sendResult(key: key, id: id, result: .object([:]))
        } catch {
            sendError(key: key, id: id, code: -32000, message: error.localizedDescription)
        }
    }

    /// ACP clients title MCP permission requests differently: `ide__ask_user`,
    /// `mcp__rxcode-ide__ide__ask_user` (Claude), `Tool: rxcode-ide/ide__ask_user`
    /// (Codex), `rxcode-ide_ide__ask_user` (opencode), `MCP Tool ide__ask_user`
    /// with `rawInput.ServerName = "rxcode-ide"` (Google Antigravity), or the JSON
    /// arguments with the tool named only in the "Always allow" options (Gemini).
    nonisolated static func isAskUserPermission(_ params: JSONValue) -> Bool {
        let toolName = IDEToolRegistry.askUser.name
        let toolCall = params.objectValue?["toolCall"]?.objectValue ?? [:]
        if ideToolName(in: toolCall) == toolName { return true }
        let labels = [toolCall["title"]?.stringValue, toolCall["kind"]?.stringValue]
            + (params.objectValue?["options"]?.arrayValue ?? []).map { $0.objectValue?["name"]?.stringValue }
        if labels.contains(where: { $0 == "AskUserQuestion" || $0?.contains(toolName) == true }) { return true }
        // Fall back to the tool's distinctive argument shape.
        let rawInput = toolCall["rawInput"]?.objectValue
        let input = rawInput?["Arguments"]?.objectValue
            ?? rawInput
            ?? toolCall["title"]?.stringValue.flatMap { try? JSONDecoder().decode([String: JSONValue].self, from: Data($0.utf8)) }
        return input?["question"]?.stringValue != nil && input?["options"]?.arrayValue != nil
    }

    private nonisolated static func stripMCPTitlePrefix(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["Tool: ", "MCP Tool: ", "MCP Tool ", "Calling MCP Tool ", "Running MCP Tool "] {
            if trimmed.count >= prefix.count,
               trimmed.prefix(prefix.count).caseInsensitiveCompare(prefix) == .orderedSame {
                return String(trimmed.dropFirst(prefix.count))
            }
        }
        return trimmed
    }

    /// Extracts the unqualified RxCode IDE tool name when an ACP `toolCall`
    /// unambiguously identifies a tool served by `rxcode-ide`.
    nonisolated static func ideToolName(in toolCall: [String: JSONValue]) -> String? {
        let title = toolCall["title"]?.stringValue ?? ""
        let label = stripMCPTitlePrefix(title)

        if let server = toolCall["serverName"]?.stringValue {
            guard server == "rxcode-ide" else { return nil }
            return label.isEmpty ? nil : label
        }

        for prefix in ["rxcode-ide/", "rxcode-ide_", IDEToolRegistry.mcpToolPrefix] where label.hasPrefix(prefix) {
            let name = String(label.dropFirst(prefix.count))
            return name.isEmpty ? nil : name
        }

        // Google Antigravity (`agy acp`) invokes MCP tools through its
        // `call_mcp_tool` wrapper, titling the permission request
        // `MCP Tool <ToolName>` (or `call_mcp_tool`) and carrying
        // `ServerName` and `ToolName` in `rawInput`.
        if let rawInput = toolCall["rawInput"]?.objectValue {
            let rawServer = rawInput["ServerName"]?.stringValue
                ?? rawInput["serverName"]?.stringValue
                ?? rawInput["server_name"]?.stringValue
            let rawTool = rawInput["ToolName"]?.stringValue
                ?? rawInput["toolName"]?.stringValue
                ?? rawInput["tool_name"]?.stringValue
            if rawServer == "rxcode-ide", let rawTool, !rawTool.isEmpty {
                let normalizedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
                let matchesWrapperTitle = normalizedTitle.isEmpty
                    || normalizedTitle.caseInsensitiveCompare("call_mcp_tool") == .orderedSame
                    || label == rawTool
                if matchesWrapperTitle {
                    return rawTool
                }
            }
        }

        return nil
    }

    nonisolated static func isIDEPermissionExempt(_ toolCall: [String: JSONValue]) -> Bool {
        guard let name = ideToolName(in: toolCall) else { return false }
        return IDEToolRegistry.toolNamesWithoutApproval.contains(name)
    }

    func startPermissionRequest(key: String, id: JSONValue, params: JSONValue) {
        guard let entry = sessions[key], entry.acceptingUpdates, !entry.cancellationRequested else {
            sendCancelledPermission(key: key, id: id)
            return
        }
        // Waiting for a UI decision must leave the stdout reader free to
        // receive steer and prompt responses, including after session/cancel.
        let toolUseId = params["toolCall"]?["toolCallId"]?.stringValue ?? UUID().uuidString
        let task = Task {
            await handleSessionRequestPermission(key: key, id: id, toolUseId: toolUseId, params: params,
                                                 streamId: entry.currentStreamId, generation: entry.generation)
        }
        mutateSession(key) { $0.permissionRequests[id] = PendingPermission(toolUseId: toolUseId, params: params, task: task) }
        if entry.steeringMode == .overlappingPrompt {
            publishSteeringAvailability(key: key)
        }
    }

    /// Answers a permission request with an option actually offered by the agent.
    @discardableResult
    func sendSelectedOption(key: String, id: JSONValue, params: JSONValue, kind: String) -> Bool {
        guard let optionId = params["options"]?.arrayValue?
            .first(where: { $0["kind"]?.stringValue == kind })?["optionId"]?.stringValue else { return false }
        sendResult(key: key, id: id, result: .object([
            "outcome": .object([
                "outcome": .string("selected"),
                "optionId": .string(optionId)
            ])
        ]))
        return true
    }

    func sendCancelledPermission(key: String, id: JSONValue) {
        sendResult(key: key, id: id, result: .object([
            "outcome": .object(["outcome": .string("cancelled")])
        ]))
    }

    private func sendBypassedPermission(key: String, id: JSONValue, params: JSONValue) {
        if !sendSelectedOption(key: key, id: id, params: params, kind: "allow_once"),
           !sendSelectedOption(key: key, id: id, params: params, kind: "allow_always") {
            sendCancelledPermission(key: key, id: id)
        }
    }

    func bypassPendingPermissions(key: String) -> [String] {
        guard let requests = sessions[key]?.permissionRequests else { return [] }
        var resolved: [String] = []
        for (id, request) in requests where !Self.isAskUserPermission(request.params) {
            mutateSession(key) { $0.permissionRequests.removeValue(forKey: id) }
            sendBypassedPermission(key: key, id: id, params: request.params)
            request.task.cancel()
            resolved.append(request.toolUseId)
        }
        if sessions[key]?.steeringMode == .overlappingPrompt {
            publishSteeringAvailability(key: key)
        }
        return resolved
    }

    func cancelPermissionRequests(key: String) {
        guard let requests = sessions[key]?.permissionRequests, !requests.isEmpty else { return }
        mutateSession(key) { $0.permissionRequests.removeAll() }
        for (id, request) in requests {
            sendCancelledPermission(key: key, id: id)
            request.task.cancel()
        }
    }

    private func handleSessionRequestPermission(key: String, id: JSONValue, toolUseId: String, params: JSONValue,
                                                streamId: UUID?, generation: UUID) async {
        func isCurrent() -> Bool {
            guard let entry = sessions[key], entry.currentStreamId == streamId,
                  entry.generation == generation else { return false }
            return entry.permissionRequests[id] != nil
        }
        guard isCurrent(), let entry = sessions[key] else { return }
        defer {
            if isCurrent() {
                mutateSession(key) { $0.permissionRequests.removeValue(forKey: id) }
                if sessions[key]?.steeringMode == .overlappingPrompt {
                    publishSteeringAvailability(key: key)
                }
            }
        }
        let toolCall = params.objectValue?["toolCall"]?.objectValue ?? [:]
        if entry.isEphemeral {
            let name = Self.ideToolName(in: toolCall) ?? toolCall["title"]?.stringValue
            let presentation = DebateTools.presentations.contains { $0.name == name }
            let allowed = entry.hasIDEBridge && (Self.isAskUserPermission(params) || presentation)
            logger.info("[ACP] ephemeral permission title=\(toolCall["title"]?.stringValue ?? "-", privacy: .public) allowed=\(allowed, privacy: .public)")
            let option = params.objectValue?["options"]?.arrayValue?
                .first { $0.objectValue?["kind"]?.stringValue == (allowed ? "allow_once" : "reject_once") }?
                .objectValue?["optionId"]?.stringValue
            if let option {
                sendResult(key: key, id: id, result: .object([
                    "outcome": .object([
                        "outcome": .string("selected"),
                        "optionId": .string(option)
                    ])
                ]))
            } else {
                sendCancelledPermission(key: key, id: id)
            }
            return
        }
        let toolName = toolCall["title"]?.stringValue ?? toolCall["kind"]?.stringValue ?? "tool"
        let toolInput = toolCall["rawInput"]?.objectValue ?? [:]
        let toolKind = toolCall["kind"]?.stringValue
        let isQuestion = Self.isAskUserPermission(params)
        logger.info("[ACP] permission request tool=\(toolName, privacy: .public) id=\(toolUseId, privacy: .public)")

        if entry.hasIDEBridge, Self.isIDEPermissionExempt(toolCall),
           sendSelectedOption(key: key, id: id, params: params, kind: "allow_once")
           || sendSelectedOption(key: key, id: id, params: params, kind: "allow_always") {
            logger.info("[ACP] auto-approved IDE tool=\(toolName, privacy: .public) id=\(toolUseId, privacy: .public)")
            return
        }
        if !isQuestion, entry.permissionMode == .bypassPermissions {
            sendBypassedPermission(key: key, id: id, params: params)
            return
        }
        if !isQuestion, entry.permissionMode == .acceptEdits, toolKind?.lowercased() == "edit",
           !ComputerUsePresentation.recognizes(toolName),
           sendSelectedOption(key: key, id: id, params: params, kind: "allow_once") {
            return
        }

        guard let server = permissionServer else {
            let optionId = params.objectValue?["options"]?.arrayValue?
                .first(where: { $0.objectValue?["kind"]?.stringValue == "allow_once" })?
                .objectValue?["optionId"]?.stringValue ?? "allow"
            logger.warning("[ACP] no permission server — auto-allowing \(toolName, privacy: .public) via optionId=\(optionId, privacy: .public)")
            sendResult(key: key, id: id, result: .object([
                "outcome": .object([
                    "outcome": .string("selected"),
                    "optionId": .string(optionId)
                ])
            ]))
            return
        }

        var reviewNote: String?
        if entry.permissionMode == .auto,
           (entry.useThreadModelForAutoReview || entry.modeSelector?.isAutoActive != true),
           !isQuestion,
           !ComputerUsePresentation.recognizes(toolName) {
            let request = PermissionReviewRequest(
                agentName: entry.spec.displayName,
                projectPath: entry.cwd,
                toolTitle: toolName,
                toolKind: toolKind,
                toolInput: toolInput,
                toolPaths: (toolCall["locations"]?.arrayValue ?? []).compactMap { $0.objectValue?["path"]?.stringValue }
                    + Self.diffEntries(in: toolCall).map(\.path)
            )
            let review: PermissionReview? = if entry.useThreadModelForAutoReview {
                await reviewWithThreadModel(request, spec: entry.spec, model: entry.model)
            } else {
                await autoReview?(request)
            }
            guard isCurrent(), let current = sessions[key] else { return }
            if current.permissionMode == .auto, let review {
                if review.isLowRisk, sendSelectedOption(key: key, id: id, params: params, kind: "allow_once") {
                    logger.info("[ACP] auto review approved tool=\(toolName, privacy: .public) reviewer=\(review.reviewer, privacy: .public)")
                    return
                }
                reviewNote = review.reason
            }
        }

        let decision = await server.requestDecision(
            toolUseId: toolUseId,
            sessionId: entry.agentSessionId,
            toolName: toolName,
            toolInput: toolInput,
            mode: sessions[key]?.permissionMode,
            autoApproveReadOnlyBash: reviewNote == nil,
            // Auto runs through the agent's own auto mode or RxCode's reviewer
            // above. A request that still gets here goes to the user.
            agentReviewsAuto: true,
            reviewNote: reviewNote
        )
        guard isCurrent() else { return }
        logger.info("[ACP] permission decision tool=\(toolName, privacy: .public) decision=\(String(describing: decision), privacy: .public)")

        let wantKind: String
        switch decision {
        case .allowSessionTool, .allowAlwaysCommand:
            // Broad grants map to the agent's own "always" option so it stops asking.
            wantKind = "allow_always"
        case .allow, .allowAndSetMode:
            wantKind = "allow_once"
        case .deny, .denyWithReason:
            wantKind = "reject_once"
        }
        if sendSelectedOption(key: key, id: id, params: params, kind: wantKind) { return }
        if wantKind == "allow_always", sendSelectedOption(key: key, id: id, params: params, kind: "allow_once") { return }
        sendCancelledPermission(key: key, id: id)
    }
}
