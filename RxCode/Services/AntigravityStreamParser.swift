import Foundation
import RxCodeCore

// MARK: - Antigravity Model Catalog

struct AntigravityModelCatalog: Sendable, Equatable {
    let models: [AgentModel]
    let reasoningLevelsByModel: [String: [ReasoningLevel]]

    static let empty = AntigravityModelCatalog(models: [], reasoningLevelsByModel: [:])
}

// MARK: - Antigravity Stream & Catalog Parser

/// Translates `agy --output-format stream-json` NDJSON lines into RxCode `StreamEvent`s
/// and parses `agy --output-format json models` catalogs.
struct AntigravityStreamParser: Sendable {
    private static let effortOrder = ["none", "low", "medium", "high", "xhigh", "max"]
    private static let effortLabels: [String: String] = [
        "none": "None",
        "low": "Low",
        "medium": "Medium",
        "high": "High",
        "xhigh": "XHigh",
        "max": "Max",
    ]

    private var lastConversationId: String?
    private var replayedUserSteps: Set<Int> = []
    private var startedTools: Set<String> = []
    private var completedTools: Set<String> = []
    private var streamedTextInTurn = false

    mutating func parse(line: String) -> [StreamEvent] {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"),
              let data = trimmed.data(using: .utf8),
              let value = try? JSONDecoder().decode(JSONValue.self, from: data),
              let obj = value.objectValue,
              let event = obj["event"]?.stringValue
        else { return [] }

        if let cid = obj["conversation_id"]?.stringValue, !cid.isEmpty {
            lastConversationId = cid
        }

        switch event {
        case "init":
            return parseInit(obj)
        case "step_update":
            return parseStepUpdate(obj)
        case "result":
            return parseResult(obj)
        default:
            return []
        }
    }

    private mutating func parseInit(_ obj: [String: JSONValue]) -> [StreamEvent] {
        let initObj = obj["init"]?.objectValue
        let sessionId = obj["conversation_id"]?.stringValue ?? lastConversationId
        let model = initObj?["model"]?.stringValue
        let tools = initObj?["tools"]?.arrayValue?.compactMap(\.stringValue)
        return [
            .system(SystemEvent(
                subtype: "init",
                sessionId: sessionId,
                tools: tools,
                model: model,
                claudeCodeVersion: nil
            ))
        ]
    }

    private mutating func parseStepUpdate(_ obj: [String: JSONValue]) -> [StreamEvent] {
        guard let update = obj["step_update"]?.objectValue else { return [] }
        if let cid = update["conversation_id"]?.stringValue, !cid.isEmpty {
            lastConversationId = cid
        }
        let stepIndex = update["step_index"]?.intValue ?? 0
        let state = update["state"]?.stringValue ?? ""
        let stepType = update["step_type"]?.stringValue ?? ""

        switch stepType {
        case "user_input":
            guard replayedUserSteps.insert(stepIndex).inserted else { return [] }
            return [.user(UserMessage(toolUseId: nil, content: "", isError: false, isReplay: true))]

        case "agent_response":
            guard let delta = update["text_delta"]?.stringValue, !delta.isEmpty else { return [] }
            streamedTextInTurn = true
            return [.textDelta(delta)]

        case "agent_thought":
            let delta = update["thinking_delta"]?.stringValue ?? update["text_delta"]?.stringValue
            guard let delta, !delta.isEmpty else { return [] }
            return [.thinkingDelta(delta)]

        case "tool":
            let toolId = "agy-step-\(stepIndex)"
            let toolInfo = update["tool_info"]?.objectValue
            let rawName = toolInfo?["name"]?.stringValue ?? update["tool_name"]?.stringValue ?? "tool"
            let rawParams = toolInfo?["parameters"]?.objectValue ?? [:]
            let (name, input) = Self.normalizeTool(name: rawName, parameters: rawParams)
            var events: [StreamEvent] = []
            if startedTools.insert(toolId).inserted {
                events.append(.assistant(AssistantMessage(
                    role: "assistant",
                    content: [.toolUse(id: toolId, name: name, input: input)]
                )))
            }
            if (state == "DONE" || state == "ERROR") && completedTools.insert(toolId).inserted {
                let errorMsg = toolInfo?["error"]?.objectValue?["message"]?.stringValue
                let isError = state == "ERROR" || errorMsg != nil
                let output = toolInfo?["output"]?.stringValue
                    ?? errorMsg
                    ?? (isError ? "Tool failed" : "Done")
                events.append(.user(UserMessage(toolUseId: toolId, content: output, isError: isError)))
            }
            return events

        case "subagent":
            let toolId = "agy-step-\(stepIndex)"
            let info = update["subagent_info"]?.objectValue ?? [:]
            var events: [StreamEvent] = []
            if startedTools.insert(toolId).inserted {
                events.append(.assistant(AssistantMessage(
                    role: "assistant",
                    content: [.toolUse(id: toolId, name: "Agent", input: info)]
                )))
            }
            if (state == "DONE" || state == "ERROR") && completedTools.insert(toolId).inserted {
                let isError = state == "ERROR"
                events.append(.user(UserMessage(
                    toolUseId: toolId,
                    content: isError ? "Subagent failed" : "Done",
                    isError: isError
                )))
            }
            return events

        default:
            return []
        }
    }

    private mutating func parseResult(_ obj: [String: JSONValue]) -> [StreamEvent] {
        let res = obj["result"]?.objectValue ?? obj
        let sessionId = res["conversation_id"]?.stringValue
            ?? obj["conversation_id"]?.stringValue
            ?? lastConversationId
            ?? ""
        let status = res["status"]?.stringValue ?? "SUCCESS"
        let isError = status != "SUCCESS"
        let durationMs: Double? = if case .number(let seconds) = res["duration_seconds"] {
            seconds * 1000
        } else {
            nil
        }
        let totalTurns = res["num_turns"]?.intValue
        let usage: UsageInfo? = res["usage"]?.objectValue.map { u in
            UsageInfo(
                inputTokens: u["input_tokens"]?.intValue ?? 0,
                outputTokens: u["output_tokens"]?.intValue ?? 0,
                cacheCreationInputTokens: 0,
                cacheReadInputTokens: u["cache_read_tokens"]?.intValue ?? 0
            )
        }

        var events: [StreamEvent] = []
        if !streamedTextInTurn, let response = res["response"]?.stringValue, !response.isEmpty {
            events.append(.textDelta(response))
        }
        if isError {
            let detail = Self.extractResultError(res)
            if !detail.isEmpty {
                events.append(.user(UserMessage(toolUseId: nil, content: detail, isError: true)))
            }
        }
        streamedTextInTurn = false
        events.append(.result(ResultEvent(
            durationMs: durationMs,
            totalCostUsd: nil,
            sessionId: sessionId,
            isError: isError,
            totalTurns: totalTurns,
            usage: usage,
            contextWindow: nil
        )))
        return events
    }

    private static func extractResultError(_ res: [String: JSONValue]) -> String {
        if let short = res["short_error"]?.stringValue, !short.isEmpty { return short }
        if let errStr = res["error"]?.stringValue, !errStr.isEmpty { return errStr }
        if let errMsg = res["error"]?.objectValue?["message"]?.stringValue, !errMsg.isEmpty { return errMsg }
        if let denied = res["denied_actions"]?.arrayValue, !denied.isEmpty {
            let names = denied.compactMap { $0["tool_name"]?.stringValue ?? $0["action"]?.stringValue }
            if !names.isEmpty {
                return "Antigravity CLI denied \(names.joined(separator: ", ")) in non-interactive mode. Switch permission mode to Auto or Bypass Permissions."
            }
        }
        if let reason = res["finished_reason"]?.stringValue, !reason.isEmpty {
            return "Antigravity CLI ended with \(reason)."
        }
        let status = res["status"]?.stringValue ?? "ERROR"
        return "Antigravity CLI returned \(status)."
    }

    static func normalizeTool(name: String, parameters: [String: JSONValue]) -> (String, [String: JSONValue]) {
        var input = parameters
        switch name.lowercased() {
        case "read_file", "view_file":
            if input["file_path"] == nil, let path = input["Path"] ?? input["path"] ?? input["AbsolutePath"] {
                input["file_path"] = path
            }
            return ("Read", input)
        case "write_to_file", "write_file":
            if input["file_path"] == nil, let path = input["Path"] ?? input["path"] ?? input["TargetFile"] {
                input["file_path"] = path
            }
            return ("Write", input)
        case "edit_file", "replace_file_content", "multi_replace_file_content":
            if input["file_path"] == nil, let path = input["Path"] ?? input["path"] ?? input["TargetFile"] {
                input["file_path"] = path
            }
            return ("Edit", input)
        case "run_command", "bash":
            if input["command"] == nil, let cmd = input["CommandLine"] ?? input["cmd"] {
                input["command"] = cmd
            }
            return ("Bash", input)
        case "grep_search", "grep":
            if input["pattern"] == nil, let pat = input["Query"] ?? input["query"] {
                input["pattern"] = pat
            }
            return ("Grep", input)
        case "find_by_name", "list_dir", "glob":
            if input["pattern"] == nil, let pat = input["Pattern"] ?? input["SearchDirectory"] ?? input["DirectoryPath"] {
                input["pattern"] = pat
            }
            return ("Glob", input)
        default:
            return (name, input)
        }
    }

    // MARK: - Model Catalog & Effort Normalization

    /// Strip any legacy `antigravity::` ACP composite prefix from a stored model ID.
    static func normalizedModelID(_ model: String?) -> String? {
        guard var trimmed = model?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        if let separator = trimmed.range(of: "::") {
            trimmed = String(trimmed[separator.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Split an effort-suffixed `agy` model ID (e.g. `gemini-4-neon-high`) into
    /// `(baseID: "gemini-4-neon", effort: "high")`. Models without an effort suffix
    /// (e.g. `gemini-pro-orchestrator-neon`) return `(id, nil)`.
    static func splitModelEffortVariant(id: String, label: String? = nil) -> (baseID: String, baseLabel: String?, effort: String?) {
        for effort in effortOrder {
            let suffix = "-\(effort)"
            guard id.lowercased().hasSuffix(suffix), id.count > suffix.count else { continue }
            let baseID = String(id.dropLast(suffix.count))
            var baseLabel = label
            if let label, let effortTitle = effortLabels[effort] {
                let parens = " (\(effortTitle))"
                if label.hasSuffix(parens) {
                    baseLabel = String(label.dropLast(parens.count))
                }
            }
            return (baseID, baseLabel, effort)
        }
        return (id, label, nil)
    }

    /// Parse `agy --output-format json models` output into grouped base models and
    /// per-model thinking levels.
    static func parseModelCatalog(from output: String) -> AntigravityModelCatalog {
        let jsonLines = output.components(separatedBy: .newlines).compactMap { rawLine -> String? in
            // Spinner frames may precede JSON via carriage returns.
            let candidate = rawLine.components(separatedBy: "\r").last?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return candidate.hasPrefix("{") ? candidate : nil
        }
        guard let jsonLine = jsonLines.last,
              let data = jsonLine.data(using: .utf8),
              let root = try? JSONDecoder().decode(JSONValue.self, from: data),
              let entries = root["command"]?["data"]?["models"]?.arrayValue
        else {
            return parsePlainTextModelCatalog(from: output)
        }

        let rawItems: [(id: String, label: String)] = entries.compactMap { entry in
            guard let id = entry["id"]?.stringValue, !id.isEmpty else { return nil }
            let label = entry["label"]?.stringValue ?? id
            return (id, label)
        }
        return groupModelEntries(rawItems)
    }

    private static func parsePlainTextModelCatalog(from output: String) -> AntigravityModelCatalog {
        let items: [(id: String, label: String)] = output.components(separatedBy: .newlines).compactMap { rawLine in
            let line = (rawLine.components(separatedBy: "\r").last ?? rawLine)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, !line.hasPrefix("Fetching") else { return nil }
            if line.contains("\t") {
                let parts = line.split(separator: "\t", maxSplits: 1).map(String.init)
                guard !parts[0].isEmpty else { return nil }
                return (parts[0], parts.count > 1 ? parts[1] : parts[0])
            }
            let pieces = line.split(maxSplits: 1, whereSeparator: \.isWhitespace).map(String.init)
            guard pieces.count == 2, !pieces[0].isEmpty else { return nil }
            return (pieces[0], pieces[1].trimmingCharacters(in: .whitespaces))
        }
        return groupModelEntries(items)
    }

    private static func groupModelEntries(_ items: [(id: String, label: String)]) -> AntigravityModelCatalog {
        var order: [String] = []
        var displayNameByID: [String: String] = [:]
        var effortsByID: [String: Set<String>] = [:]

        for item in items {
            let split = splitModelEffortVariant(id: item.id, label: item.label)
            if displayNameByID[split.baseID] == nil {
                order.append(split.baseID)
                displayNameByID[split.baseID] = split.baseLabel ?? item.label
            }
            if let effort = split.effort {
                effortsByID[split.baseID, default: []].insert(effort)
            }
        }

        let models = order.map { id in
            AgentModel(
                provider: .antigravity,
                id: id,
                displayName: displayNameByID[id] ?? id,
                description: "Google Antigravity"
            )
        }

        var levelsByModel: [String: [ReasoningLevel]] = [:]
        for (id, efforts) in effortsByID where !efforts.isEmpty {
            let ordered = effortOrder.filter { efforts.contains($0) }
            levelsByModel[id] = .levels(ordered)
        }

        return AntigravityModelCatalog(models: models, reasoningLevelsByModel: levelsByModel)
    }

    /// Extract the `response` text from `agy -p=... --output-format json`.
    static func parseOneShotResponse(from output: String) -> String? {
        let lines = output.components(separatedBy: .newlines).compactMap { rawLine -> String? in
            let candidate = (rawLine.components(separatedBy: "\r").last ?? rawLine)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return candidate.hasPrefix("{") ? candidate : nil
        }
        guard let line = lines.last,
              let data = line.data(using: .utf8),
              let root = try? JSONDecoder().decode(JSONValue.self, from: data)
        else { return nil }
        return root["response"]?.stringValue ?? root["result"]?["response"]?.stringValue
    }
}
