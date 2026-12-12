import Foundation
import RxCodeCore
import os

// MARK: - File / Capability / Tool-Call Helpers

extension ACPService {

    /// Runs a standalone text request without adding a chat thread or keeping
    /// the ACP process in the session pool. Auto Review also rejects tool calls.
    func generatePlainResponse(
        prompt: String,
        model: String?,
        spec: ACPClientSpec,
        cwd: String,
        textOnly: Bool = false
    ) async -> String? {
        let streamId = UUID()
        if textOnly { textOnlyTurns.insert(streamId) }
        let timeout = Task {
            try? await Task.sleep(for: .seconds(textOnly ? 30 : 90))
            if !Task.isCancelled {
                if textOnly { stopPlainResponse(streamId: streamId) } else { cancel(streamId: streamId) }
            }
        }
        defer {
            timeout.cancel()
            textOnlyTurns.remove(streamId)
        }

        return await withTaskCancellationHandler {
            let stream = send(
                streamId: streamId,
                prompt: prompt,
                cwd: cwd,
                sessionId: nil,
                model: model,
                spec: spec,
                permissionMode: .default,
                clientSessionKey: "suggestion-\(streamId.uuidString)",
                isEphemeral: true
            )
            var response = ""
            var completed = false
            for await event in stream {
                switch event {
                case .unknown(let raw):
                    if let data = raw.data(using: .utf8),
                       let frame = try? JSONDecoder().decode(JSONValue.self, from: data),
                       frame.objectValue?["type"]?.stringValue == "content_block_delta",
                       frame.objectValue?["delta"]?.objectValue?["type"]?.stringValue == "text_delta",
                       let text = frame.objectValue?["delta"]?.objectValue?["text"]?.stringValue {
                        response += text
                    }
                case .textDelta(let text):
                    response += text
                case .assistant(let message):
                    for block in message.content {
                        if case .text(let text) = block { response += text }
                        if textOnly, case .toolUse = block {
                            stopPlainResponse(streamId: streamId)
                            return nil
                        }
                    }
                case .result(let result):
                    if result.isError { return nil }
                    completed = true
                default:
                    break
                }
            }
            let trimmed = response.trimmingCharacters(in: .whitespacesAndNewlines)
            return completed && !Task.isCancelled && !trimmed.isEmpty ? trimmed : nil
        } onCancel: {
            Task {
                if textOnly { await self.stopPlainResponse(streamId: streamId) } else { await self.cancel(streamId: streamId) }
            }
        }
    }

    func stopPlainResponse(streamId: UUID) {
        turnTasks[streamId]?.cancel()
        if let key = streamToKey[streamId], sessions[key]?.isEphemeral == true {
            killSession(key: key)
        } else {
            cancel(streamId: streamId)
        }
    }

    // MARK: - File Helpers

    static func readTextFile(path: String, line: Int?, limit: Int?) throws -> String {
        let url = URL(fileURLWithPath: path)
        let text = try String(contentsOf: url, encoding: .utf8)
        if line == nil && limit == nil { return text }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        let start = max(0, (line ?? 1) - 1)
        let end = limit.map { min(lines.count, start + $0) } ?? lines.count
        guard start < lines.count else { return "" }
        return lines[start..<end].joined(separator: "\n")
    }

    static func writeTextFile(path: String, content: String) throws {
        let url = URL(fileURLWithPath: path)
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try content.write(to: url, atomically: true, encoding: .utf8)
    }

    // MARK: - Capability Helpers

    nonisolated static func agentSupportsResumeSession(_ initResult: JSONValue) -> Bool {
        let caps = initResult.objectValue?["agentCapabilities"]?.objectValue
        let sessionCaps = caps?["sessionCapabilities"]?.objectValue ?? caps?["session_capabilities"]?.objectValue
        guard let resume = sessionCaps?["resume"] else { return false }
        switch resume {
        case .null: return false
        case .bool(let flag): return flag
        case .object, .array, .string, .number: return true
        }
    }

    nonisolated static func agentSupportsLoadSession(_ initResult: JSONValue) -> Bool {
        let caps = initResult.objectValue?["agentCapabilities"]?.objectValue
        if caps?["loadSession"]?.boolValue == true || caps?["load_session"]?.boolValue == true {
            return true
        }
        let sessionCaps = caps?["sessionCapabilities"]?.objectValue ?? caps?["session_capabilities"]?.objectValue
        guard let load = sessionCaps?["load"] else { return false }
        switch load {
        case .null: return false
        case .bool(let flag): return flag
        case .object, .array, .string, .number: return true
        }
    }

    func agentSupportsLoadSession(_ initResult: JSONValue) -> Bool {
        Self.agentSupportsLoadSession(initResult)
    }

    func agentSupportsMCPTransport(_ transport: String, initResult: JSONValue) -> Bool {
        guard transport == "http" || transport == "sse" else { return true }
        return initResult
            .objectValue?["agentCapabilities"]?
            .objectValue?["mcpCapabilities"]?
            .objectValue?[transport]?
            .boolValue ?? false
    }

    func supportedMCPServers(_ servers: [JSONValue], initResult: JSONValue) -> [JSONValue] {
        let mcpCaps = initResult.objectValue?["agentCapabilities"]?.objectValue?["mcpCapabilities"]
        logger.info("[ACP-MCP] agent advertised mcpCapabilities=\(mcpCaps?.shortDescription ?? "<nil>", privacy: .public) (http=\(mcpCaps?.objectValue?["http"]?.boolValue == true) sse=\(mcpCaps?.objectValue?["sse"]?.boolValue == true))")

        var supported: [JSONValue] = []
        var dropped: [String] = []

        for server in servers {
            let obj = server.objectValue
            let transport = obj?["type"]?.stringValue ?? "stdio"
            let name = obj?["name"]?.stringValue ?? "<unnamed>"
            if agentSupportsMCPTransport(transport, initResult: initResult) {
                logger.info("[ACP-MCP] passing entry name=\(name, privacy: .public) transport=\(transport, privacy: .public)")
                supported.append(server)
            } else {
                logger.info("[ACP-MCP] dropping entry name=\(name, privacy: .public) transport=\(transport, privacy: .public) — agent doesn't advertise capability")
                dropped.append("\(name):\(transport)")
            }
        }

        if !dropped.isEmpty {
            logger.info("[ACP-MCP] dropping unsupported MCP transports: \(dropped.joined(separator: ", "), privacy: .public)")
        }
        logger.info("[ACP-MCP] passing \(supported.count, privacy: .public)/\(servers.count, privacy: .public) mcpServers after initialize capability check")
        return supported
    }

    /// Scans a `session/new` (or `session/load`) response for the first
    /// `SessionConfigOption` with `category: "model"` and `type: "select"`,
    /// retaining provider metadata while flattening grouped options.
    static func parseModelConfig(from result: JSONValue) -> ACPModelConfig? {
        guard let configOptions = result.objectValue?["configOptions"]?.arrayValue else { return nil }
        for option in configOptions {
            guard let obj = option.objectValue,
                  obj["category"]?.stringValue == "model",
                  obj["type"]?.stringValue == "select",
                  let configId = obj["id"]?.stringValue,
                  let opts = obj["options"]?.arrayValue
            else { continue }

            var flattened: [ACPModelOption] = []
            for entry in opts {
                guard let entryObj = entry.objectValue else { continue }
                if let groupOpts = entryObj["options"]?.arrayValue {
                    for groupEntry in groupOpts {
                        if var parsed = parseSelectOption(groupEntry) {
                            parsed.groupId = entryObj["group"]?.stringValue
                            parsed.groupName = entryObj["name"]?.stringValue
                            flattened.append(parsed)
                        }
                    }
                } else if let parsed = parseSelectOption(entry) {
                    flattened.append(parsed)
                }
            }
            guard !flattened.isEmpty else { continue }
            return ACPModelConfig(
                configId: configId,
                currentValue: obj["currentValue"]?.stringValue,
                options: flattened
            )
        }
        return nil
    }

    struct ThinkingSelector: Sendable {
        let id: String
        var currentValue: String?
        let levels: [ReasoningLevel]
    }

    static func parseThinkingSelector(from result: JSONValue) -> ThinkingSelector? {
        for config in result["configOptions"]?.arrayValue ?? [] {
            guard config["category"]?.stringValue == "thought_level",
                  config["type"]?.stringValue == "select",
                  let id = config["id"]?.stringValue, !id.isEmpty else { continue }
            var seen = Set<String>()
            let levels = (config["options"]?.arrayValue ?? []).flatMap { entry in
                (entry["options"]?.arrayValue ?? [entry]).compactMap { option -> ReasoningLevel? in
                    guard let value = option["value"]?.stringValue, !value.isEmpty,
                          seen.insert(value).inserted else { return nil }
                    return ReasoningLevel(
                        id: value, displayName: option["name"]?.stringValue ?? value,
                        levelDescription: option["description"]?.stringValue
                    )
                }
            }
            if !levels.isEmpty {
                return ThinkingSelector(id: id, currentValue: config["currentValue"]?.stringValue, levels: levels)
            }
        }
        return nil
    }

    // MARK: - Tool Call Normalization

    struct NormalizedToolCall {
        let name: String
        let input: [String: JSONValue]
    }

    /// Extracts `{type: "diff", path, oldText, newText}` entries from a
    /// session/update payload's `content` array. Returns `[]` for non-edit
    /// kinds or absent content.
    static func diffEntries(in update: [String: JSONValue]) -> [(path: String, oldText: String?, newText: String)] {
        guard let content = update["content"]?.arrayValue else { return [] }
        var out: [(path: String, oldText: String?, newText: String)] = []
        for entry in content {
            guard let obj = entry.objectValue,
                  obj["type"]?.stringValue == "diff",
                  let path = obj["path"]?.stringValue,
                  let newText = obj["newText"]?.stringValue
            else { continue }
            let oldText = obj["oldText"]?.stringValue
            out.append((path: path, oldText: oldText, newText: newText))
        }
        return out
    }

    /// Translates an ACP tool_call payload into a Claude-shaped (name, input).
    static func normalizeToolCall(
        kind: String?,
        title: String,
        update: [String: JSONValue],
        rawInput: [String: JSONValue]
    ) -> NormalizedToolCall {
        let normalizedKind = (kind ?? "").lowercased()
        let diffs = diffEntries(in: update)
        if normalizedKind == "edit" || !diffs.isEmpty {
            if !diffs.isEmpty {
                if diffs.count == 1 {
                    let only = diffs[0]
                    let oldText = only.oldText ?? ""
                    if oldText.isEmpty {
                        return NormalizedToolCall(
                            name: "Write",
                            input: [
                                "file_path": .string(only.path),
                                "content": .string(only.newText)
                            ]
                        )
                    }
                    return NormalizedToolCall(
                        name: "Edit",
                        input: [
                            "file_path": .string(only.path),
                            "old_string": .string(oldText),
                            "new_string": .string(only.newText)
                        ]
                    )
                }
                let primaryPath = diffs.first!.path
                let edits: [JSONValue] = diffs.filter { $0.path == primaryPath }.map { d in
                    .object([
                        "old_string": .string(d.oldText ?? ""),
                        "new_string": .string(d.newText)
                    ])
                }
                return NormalizedToolCall(
                    name: "MultiEdit",
                    input: [
                        "file_path": .string(primaryPath),
                        "edits": .array(edits)
                    ]
                )
            }
            var input = rawInput
            if input["file_path"] == nil,
               let path = (update["locations"]?.arrayValue?.first?.objectValue?["path"]?.stringValue) {
                input["file_path"] = .string(path)
            }
            return NormalizedToolCall(name: "Edit", input: input)
        }

        if normalizedKind == "execute" {
            var input = rawInput
            input[ToolCall.acpKindInputKey] = .string("execute")
            if input["command"] == nil, !title.isEmpty,
               ToolCall(id: "", name: title, input: rawInput).shellCommandString == nil {
                input["command"] = .string(title)
            }
            return NormalizedToolCall(name: title.isEmpty ? "Bash" : title, input: input)
        }

        if normalizedKind == "read" {
            var input = rawInput
            input[ToolCall.acpKindInputKey] = .string("read")
            if input["file_path"] == nil, input["path"] == nil,
               let path = update["locations"]?.arrayValue?.first?["path"]?.stringValue {
                input["file_path"] = .string(path)
            }
            return NormalizedToolCall(name: title, input: input)
        }

        return NormalizedToolCall(name: title, input: rawInput)
    }

    /// Wraps a text chunk in the same raw-event shape Claude's CLI emits, so
    /// `AppState.handlePartialEvent` accumulates it into `state.textDeltaBuffer`.
    static func textDeltaFrame(_ text: String) -> String {
        let payload: [String: Any] = [
            "type": "content_block_delta",
            "delta": ["type": "text_delta", "text": text]
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let str = String(data: data, encoding: .utf8) else { return "" }
        return str
    }

    static func thinkingDeltaFrame(_ text: String) -> String {
        let payload: [String: Any] = [
            "type": "content_block_delta",
            "delta": ["type": "thinking_delta", "thinking": text]
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let str = String(data: data, encoding: .utf8) else { return "" }
        return str
    }

    static func parseSelectOption(_ value: JSONValue) -> ACPModelOption? {
        guard let obj = value.objectValue,
              let val = obj["value"]?.stringValue,
              let name = obj["name"]?.stringValue
        else { return nil }
        return ACPModelOption(
            value: val,
            name: name,
            description: obj["description"]?.stringValue
        )
    }

    static func modelListDescription(_ options: [ACPModelOption]) -> String {
        options.map { option in
            option.name == option.value ? option.value : "\(option.value) (\(option.name))"
        }.joined(separator: ", ")
    }
}

// MARK: - JSONValue Conveniences

extension JSONValue {
    nonisolated var intValue: Int? {
        if case .number(let n) = self { return Int(n) }
        return nil
    }
    nonisolated var shortDescription: String {
        switch self {
        case .object(let o): return "object(\(o.count) keys)"
        case .array(let a): return "array(\(a.count))"
        case .string(let s): return s.prefix(80).description
        case .number(let n): return "\(n)"
        case .bool(let b): return "\(b)"
        case .null: return "null"
        }
    }
}

// MARK: - AgentBackend Conformance

extension ACPService: AgentBackend {
    nonisolated var provider: AgentProvider { .acp }
    nonisolated var staticCapabilities: CapabilitySet { AgentProvider.acp.staticCapabilities }

    func send(_ request: BackendSendRequest) -> AsyncStream<StreamEvent> {
        guard let spec = request.acpSpec else {
            return AsyncStream<StreamEvent> { c in
                c.yield(.user(UserMessage(
                    toolUseId: nil,
                    content: "No ACP client configured. Add one in Settings → Agent.",
                    isError: true
                )))
                c.yield(.result(ResultEvent(
                    durationMs: nil, totalCostUsd: nil,
                    sessionId: request.sessionId ?? "",
                    isError: true, totalTurns: nil, usage: nil, contextWindow: nil
                )))
                c.finish()
            }
        }
        return send(
            streamId: request.streamId,
            prompt: request.prompt,
            cwd: request.cwd,
            sessionId: request.sessionId,
            model: request.model,
            effort: request.effort,
            spec: spec,
            permissionMode: request.permissionMode,
            clientSessionKey: request.clientSessionKey,
            mcpServers: request.acpMCPServers,
            isEphemeral: request.isEphemeral,
            useThreadModelForAutoReview: PermissionReviewSettings.load().reviewer == .threadModel
        )
    }
}
