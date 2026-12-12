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
}
