import Foundation
import RxCodeCore
import os

// MARK: - JSON-RPC Framing, Read Loop & Agent Messages

extension ACPService {

    // MARK: - JSON-RPC Framing

    func sendRequest(key: String, method: String, params: [String: JSONValue], requestId: Int? = nil)
        async throws -> JSONValue
    {
        try Task.checkCancellation()
        guard sessions[key] != nil else { throw ACPError.streamClosed }

        let id = requestId ?? nextRequestId(key: key)
        let frame: [String: JSONValue] = [
            "jsonrpc": .string("2.0"),
            "id": .number(Double(id)),
            "method": .string(method),
            "params": .object(params)
        ]
        try writeFrame(key: key, frame: .object(frame))
        logger.info("[ACP] → \(method, privacy: .public) id=\(id) key=\(key, privacy: .public)")

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                mutateSession(key) { $0.pending[id] = cont }
            }
        } onCancel: {
            Task { await self.cancelPendingProbeRequest(key: key, id: id) }
        }
    }

    private func cancelPendingProbeRequest(key: String, id: Int) {
        guard sessions[key]?.isEphemeral == true else { return }
        let pending = sessions[key]?.pending.removeValue(forKey: id)
        pending?.resume(throwing: CancellationError())
    }

    func sendResult(key: String, id: JSONValue, result: JSONValue) {
        let frame: [String: JSONValue] = [
            "jsonrpc": .string("2.0"),
            "id": id,
            "result": result
        ]
        try? writeFrame(key: key, frame: .object(frame))
    }

    func sendError(key: String, id: JSONValue, code: Int, message: String) {
        let frame: [String: JSONValue] = [
            "jsonrpc": .string("2.0"),
            "id": id,
            "error": .object([
                "code": .number(Double(code)),
                "message": .string(message)
            ])
        ]
        try? writeFrame(key: key, frame: .object(frame))
    }

    func writeFrame(key: String, frame: JSONValue) throws {
        guard let entry = sessions[key] else { throw ACPError.streamClosed }
        let data = try JSONEncoder().encode(frame)
        var line = data
        line.append(0x0A)
        try entry.stdin.write(contentsOf: line)
    }

    func nextRequestId(key: String) -> Int {
        var id = 0
        mutateSession(key) { entry in
            id = entry.nextId
            entry.nextId += 1
        }
        return id
    }

    func mutateSession(_ key: String, _ mutate: (inout SessionEntry) -> Void) {
        guard var entry = sessions[key] else { return }
        mutate(&entry)
        sessions[key] = entry
    }

    // MARK: - Read Loop
    //
    // We deliberately avoid `FileHandle.bytes.lines`: in practice that
    // AsyncSequence does not reliably drain Pipe-backed stdout on Darwin —
    // bytes can sit indefinitely until the writer closes the pipe. Instead we
    // use `readabilityHandler`, which is GCD-backed and fires as soon as data
    // arrives, and split into newline-delimited frames ourselves.

    static func spawnStdoutReader(
        key: String,
        generation: UUID,
        stdout: FileHandle,
        service: ACPService
    ) -> Task<Void, Never> {
        let chunkStream = AsyncStream<Data> { continuation in
            stdout.readabilityHandler = { handle in
                let data = handle.availableData
                if data.isEmpty {
                    continuation.finish()
                    handle.readabilityHandler = nil
                } else {
                    continuation.yield(data)
                }
            }
            continuation.onTermination = { _ in
                stdout.readabilityHandler = nil
            }
        }

        return Task.detached { [weak service] in
            await service?.logReaderStarted(key: key)
            var buffer = Data()
            for await chunk in chunkStream {
                if Task.isCancelled {
                    await service?.logReaderCancelled(key: key)
                    stdout.readabilityHandler = nil
                    return
                }
                buffer.append(chunk)
                while let nlIdx = buffer.firstIndex(of: 0x0A) {
                    let lineData = buffer.subdata(in: buffer.startIndex..<nlIdx)
                    buffer.removeSubrange(buffer.startIndex...nlIdx)
                    guard !lineData.isEmpty,
                          let line = String(data: lineData, encoding: .utf8) else { continue }
                    await service?.deliverStdoutLine(key: key, generation: generation, line: line, data: lineData)
                }
            }
            await service?.logReaderEOF(key: key)
        }
    }

    func logReaderStarted(key: String) {
        logger.info("[ACP] read loop started for key=\(key, privacy: .public)")
    }
    func logReaderCancelled(key: String) {
        logger.info("[ACP] read loop cancelled for key=\(key, privacy: .public)")
    }
    func logReaderEOF(key: String) {
        logger.info("[ACP] read loop EOF for key=\(key, privacy: .public)")
    }
    func logReaderError(error: Error) {
        logger.warning("[ACP] read loop error: \(error.localizedDescription, privacy: .public)")
    }

    func deliverStdoutLine(key: String, generation: UUID, line: String, data: Data) async {
        // Resolve the latest canonical key in case the entry has been
        // re-keyed (bootstrap key → agent sessionId).
        let resolved = aliasToCanonical[key] ?? key
        guard sessions[resolved]?.generation == generation else { return }
        var lineCount = 0
        mutateSession(resolved) { entry in
            entry.stdoutLineCount += 1
            lineCount = entry.stdoutLineCount
        }
        if lineCount == 1 {
            let pid = sessions[resolved]?.process.processIdentifier ?? 0
            logger.info("[ACP] first stdout line key=\(resolved, privacy: .public) pid=\(pid) line=\(line.prefix(240), privacy: .public)")
        }
        logger.info("[ACP][stdout] \(line.prefix(400), privacy: .public)")
        await handleIncoming(key: resolved, data: data)
    }

    func handleIncoming(key: String, data: Data) async {
        let value: JSONValue
        do {
            value = try JSONDecoder().decode(JSONValue.self, from: data)
        } catch {
            logger.warning("[ACP] decode failed: \(String(data: data, encoding: .utf8) ?? "<binary>", privacy: .public)")
            return
        }
        guard let obj = value.objectValue else { return }

        // Response (has "id" and "result"/"error", no "method").
        if obj["method"] == nil, let idVal = obj["id"], let idInt = idVal.intValue {
            resolveResponse(key: key, id: idInt, body: obj)
            return
        }

        // Request or notification (has "method").
        guard let method = obj["method"]?.stringValue else { return }
        let params = obj["params"] ?? .null

        if let idVal = obj["id"] {
            await handleAgentRequest(key: key, id: idVal, method: method, params: params)
        } else {
            handleAgentNotification(key: key, method: method, params: params)
        }
    }

    func resolveResponse(key: String, id: Int, body: [String: JSONValue]) {
        if let steering = sessions[key]?.steering, steering.id == id, steering.mode == .hostOwnedRPC {
            resolveSteering(key: key, body: body)
            return
        }
        if sessions[key]?.activePromptRequestIds.contains(id) == true {
            resolvePromptResponse(key: key, id: id, body: body)
            return
        }
        var cont: CheckedContinuation<JSONValue, Error>?
        mutateSession(key) { entry in
            cont = entry.pending.removeValue(forKey: id)
        }
        guard let cont else {
            logger.warning("[ACP] ← response id=\(id) had no pending continuation key=\(key, privacy: .public)")
            return
        }
        if let err = body["error"]?.objectValue {
            let summary = err["message"]?.stringValue ?? "ACP error"
            let detail = err["data"]?.objectValue?["message"]?.stringValue
            let msg = detail.map { $0 == summary ? summary : "\(summary): \($0)" } ?? summary
            let code = err["code"]?.intValue ?? -1
            logger.error("[ACP] ← error id=\(id) code=\(code) msg=\(msg, privacy: .public)")
            cont.resume(throwing: ACPError.agentError(code: code, message: msg))
        } else {
            let result = body["result"] ?? .null
            logger.info("[ACP] ← ok id=\(id) result=\(result.shortDescription, privacy: .public)")
            cont.resume(returning: result)
        }
    }

    // MARK: - Agent Notifications

    func handleAgentNotification(key: String, method: String, params: JSONValue) {
        switch method {
        case "session/update":
            if let sid = params["sessionId"]?.stringValue, sid != sessions[key]?.agentSessionId { return }
            if let update = params["update"], update["sessionUpdate"]?.stringValue == "config_option_update" {
                if let model = Self.parseModelConfig(from: update)?.currentValue {
                    mutateSession(key) { $0.model = model }
                }
                recordThinkingConfig(key: key, response: update)
                publishThinkingLevels(key: key)
            }
            guard sessions[key]?.acceptingUpdates == true else {
                let kind = params.objectValue?["update"]?.objectValue?["sessionUpdate"]?.stringValue ?? "<unknown>"
                logger.info("[ACP] ⟵ pre-prompt session/update dropped kind=\(kind, privacy: .public)")
                return
            }
            if sessions[key]?.steering != nil {
                // Keep post-request output behind the local user message, even
                // if the agent starts streaming before acknowledging the steer.
                mutateSession(key) { $0.steering?.updates.append(params) }
                return
            }
            handleSessionUpdate(key: key, params: params)
        default:
            logger.warning("[ACP] ⟵ unknown notification: \(method, privacy: .public)")
        }
    }

    func handleSessionUpdate(key: String, params: JSONValue) {
        guard let p = params.objectValue,
              let update = p["update"]?.objectValue,
              let kind = update["sessionUpdate"]?.stringValue,
              let continuation = sessions[key]?.continuation else {
            logger.warning("[ACP] session/update missing fields or no continuation key=\(key, privacy: .public)")
            return
        }

        switch kind {
        case "user_message_chunk":
            // RxCode owns the user bubbles for prompts and steers.
            break

        case "agent_message_chunk":
            if let text = update["content"]?.objectValue?["text"]?.stringValue {
                logger.info("[ACP] ⟵ agent_message_chunk len=\(text.count)")
                continuation.yield(.unknown(Self.textDeltaFrame(text)))
            } else {
                logger.warning("[ACP] agent_message_chunk had no text content")
            }

        case "agent_thought_chunk":
            if let text = update["content"]?.objectValue?["text"]?.stringValue {
                logger.info("[ACP] ⟵ agent_thought_chunk len=\(text.count)")
                continuation.yield(.unknown(Self.thinkingDeltaFrame(text)))
            }

        case "plan":
            let entries = update["entries"]?.arrayValue?.count ?? 0
            logger.info("[ACP] ⟵ plan entries=\(entries)")
            handlePlanUpdate(key: key, update: update, continuation: continuation)

        case "tool_call":
            handleToolCall(key: key, update: update, continuation: continuation)

        case "tool_call_update":
            handleToolCallUpdate(key: key, update: update, continuation: continuation)

        case "current_mode_update":
            recordAgentModeUpdate(key: key, update: update)

        case "config_option_update":
            let result = JSONValue.object(update)
            if let mode = Self.parseModeSelector(from: result)?.currentModeId {
                recordAgentModeUpdate(key: key, update: ["currentModeId": .string(mode)])
            }

        default:
            logger.warning("[ACP] ⟵ unhandled sessionUpdate kind: \(kind, privacy: .public)")
        }
    }

    func handlePlanUpdate(key: String, update: [String: JSONValue],
                          continuation: AsyncStream<StreamEvent>.Continuation) {
        guard let entries = update["entries"]?.arrayValue else { return }

        var markdown = "# Plan\n\n"
        for entry in entries {
            guard let obj = entry.objectValue else { continue }
            let status = obj["status"]?.stringValue ?? "pending"
            let content = obj["content"]?.stringValue ?? ""
            let mark: String
            switch status {
            case "completed": mark = "- [x] "
            case "in_progress": mark = "- [~] "
            default: mark = "- [ ] "
            }
            markdown += "\(mark)\(content)\n"
        }

        let planId = sessions[key]?.planSyntheticId ?? "acp-plan"
        continuation.yield(.assistant(AssistantMessage(
            role: "assistant",
            content: [.toolUse(
                id: planId,
                name: "ExitPlanMode",
                input: ["plan": .string(markdown)]
            )]
        )))
        mutateSession(key) { $0.planEmitted = true }
    }

    func handleToolCall(key: String, update: [String: JSONValue],
                        continuation: AsyncStream<StreamEvent>.Continuation) {
        guard let toolCallId = update["toolCallId"]?.stringValue else {
            logger.warning("[ACP] tool_call missing toolCallId")
            return
        }
        let kind = update["kind"]?.stringValue
        let title = update["title"]?.stringValue ?? (kind?.lowercased() == "execute" ? "" : kind ?? "tool")
        let rawInput = update["rawInput"]?.objectValue ?? [:]
        let normalized = Self.normalizeToolCall(kind: kind, title: title, update: update, rawInput: rawInput)
        let mcpTag = (normalized.name.contains("context7") || normalized.name.contains("mcp_") || title.contains("MCP")) ? " [MCP]" : ""
        logger.info("[ACP] ⟵ tool_call\(mcpTag, privacy: .public) id=\(toolCallId, privacy: .public) name=\(normalized.name, privacy: .public) title=\(title, privacy: .public) kind=\(kind ?? "<nil>", privacy: .public) inputKeys=[\(normalized.input.keys.sorted().joined(separator: ","), privacy: .public)]")

        mutateSession(key) { $0.liveToolCalls.insert(toolCallId) }

        continuation.yield(.assistant(AssistantMessage(
            role: "assistant",
            content: [.toolUse(id: toolCallId, name: normalized.name, input: normalized.input)]
        )))
    }

    func handleToolCallUpdate(key: String, update: [String: JSONValue],
                              continuation: AsyncStream<StreamEvent>.Continuation) {
        guard let toolCallId = update["toolCallId"]?.stringValue else {
            logger.warning("[ACP] tool_call_update missing toolCallId")
            return
        }
        let status = update["status"]?.stringValue ?? "completed"
        logger.info("[ACP] ⟵ tool_call_update id=\(toolCallId, privacy: .public) status=\(status, privacy: .public)")

        // If the update carries diff content (ACP allows the agent to attach
        // diffs on either tool_call or tool_call_update), re-emit a toolUse
        // with the merged input so AppState can persist the file edit when the
        // result lands. AppState merges by toolCallId, so this patches the
        // existing block in place rather than appending a duplicate.
        let diffEntries = Self.diffEntries(in: update)
        if !diffEntries.isEmpty {
            let kind = update["kind"]?.stringValue
            let title = update["title"]?.stringValue ?? kind ?? "tool"
            let rawInput = update["rawInput"]?.objectValue ?? [:]
            let normalized = Self.normalizeToolCall(kind: kind ?? "edit", title: title, update: update, rawInput: rawInput)
            logger.info("[ACP] ⟵ tool_call_update id=\(toolCallId, privacy: .public) carrying diffs=\(diffEntries.count) → patching toolUse name=\(normalized.name, privacy: .public)")
            continuation.yield(.assistant(AssistantMessage(
                role: "assistant",
                content: [.toolUse(id: toolCallId, name: normalized.name, input: normalized.input)]
            )))
        }

        // Compose tool result text from rawOutput or content[]
        var resultText = ""
        if let raw = update["rawOutput"] {
            if let s = raw.stringValue { resultText = s }
            else if let data = try? JSONEncoder().encode(raw),
                    let s = String(data: data, encoding: .utf8) { resultText = s }
        } else if let content = update["content"]?.arrayValue {
            resultText = content.compactMap { entry -> String? in
                guard let obj = entry.objectValue else { return nil }
                if obj["type"]?.stringValue == "content",
                   let inner = obj["content"]?.objectValue,
                   inner["type"]?.stringValue == "text" {
                    return inner["text"]?.stringValue
                }
                return obj["text"]?.stringValue
            }.joined(separator: "\n")
        }

        let isError = status == "failed"
        continuation.yield(.user(UserMessage(
            toolUseId: toolCallId,
            content: resultText.isEmpty ? (isError ? "Tool failed" : "Done") : resultText,
            isError: isError
        )))
    }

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
            let name = IDEToolRegistry.createPlanStoryboard.name
            let title = toolCall["title"]?.stringValue ?? ""
            let storyboard = title == name || Self.ideToolName(in: toolCall) == name
            let allowed = entry.hasIDEBridge && (Self.isAskUserPermission(params) || storyboard)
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
