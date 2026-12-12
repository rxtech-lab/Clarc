import Foundation
import RxCodeCore
import os

extension CodexAppServer {
    nonisolated func runTurn(
        streamId: UUID,
        prompt: String,
        images: [BackendSendRequest.Image] = [],
        cwd: String,
        threadId: String?,
        model: String?,
        fastMode: Bool? = nil,
        permissionMode: PermissionMode,
        planMode: Bool,
        isEphemeral: Bool = false,
        mcpConfigOverrides: [String],
        toolRole: AgentToolRole = .direct,
        allowsComputerUse: Bool = false,
        hasFallbackModel: Bool = false,
        permissionServer: PermissionServer,
        continuation: AsyncStream<StreamEvent>.Continuation
    ) async {
        let turnReceivedAt = Date()
        var activeThreadId = threadId
        do {
            guard let binary = await findCodexBinary() else { throw CodexError.binaryNotFound }
            let hasIDEBridge = Self.includesIDEServer(mcpConfigOverrides)
            let allowNativeComputerUse = allowsComputerUse && hasIDEBridge && !planMode && !isEphemeral
            let isolateMCP = hasIDEBridge || isEphemeral || mcpConfigOverrides.contains("plugins") || toolRole == .mainAgent
            let launchOverrides = mcpConfigOverrides + Self.toolRoleOverrides(toolRole, allowsComputerUse: allowNativeComputerUse)
            let isolation = isolateMCP ? try await mcpLaunchOverrides(
                binary: binary, cwd: cwd, overrides: launchOverrides, allowsComputerUse: allowNativeComputerUse,
                computerUsePluginOnly: allowNativeComputerUse && toolRole == .mainAgent
            ) : []
            try Task.checkCancellation()
            let overrides = launchOverrides + isolation
            let reusable = toolRole == .mainAgent && !isEphemeral && !planMode
            let configuration = AgentConfiguration(
                binary: binary, cwd: cwd, model: model, permissionMode: permissionMode,
                overrides: overrides, accountGeneration: await accountGeneration
            )
            let cached: AgentConnection?
            if reusable, let threadId {
                cached = try await checkoutAgentConnection(streamId: streamId, threadId: threadId,
                                                           configuration: configuration, hasIDEBridge: hasIDEBridge,
                                                           allowsComputerUse: allowNativeComputerUse)
            } else {
                if let threadId { await discardAgentConnection(threadId) }
                cached = nil
            }
            try Task.checkCancellation()
            let stdin: FileHandle
            let lines: AsyncStream<String>
            if let cached {
                stdin = cached.handles.stdin
                lines = cached.lines
            } else {
                let handles = try await spawnAppServer(binary: binary, streamId: streamId, cwd: cwd, configOverrides: overrides)
                stdin = handles.stdin
                lines = handles.stdout.fileHandleForReading.lineStream()
                try Self.writeJSONLine(Self.request(id: 1, method: "initialize", params: initializeParams()), to: stdin)
            }

            // Surface the IDE tools blurb as developer instructions only when
            // the `rxcode-ide` MCP bridge is wired into this turn's overrides.
            let ideInstructions = !isEphemeral && hasIDEBridge ? Self.ideToolsDeveloperInstructions : nil
            var turnStarted = false
            var turnCompleted = false
            var maySwitch = hasFallbackModel
            var seenUserItems = Set<String>()
            var finalUsage: UsageInfo?
            // Thread-cumulative usage before this turn's first request, and the
            // latest cumulative snapshot. Their difference is this turn's usage.
            var usageBaseline: UsageInfo?
            var latestTotalUsage: UsageInfo?
            let startedAt = Date()
            // Captured per turn so we can synthesize an `ExitPlanMode` tool call when a
            // plan-mode turn completes. Codex never emits ExitPlanMode itself — its plan
            // arrives as `turn/plan/updated` notifications (steps) and a final agent
            // message (concise summary). See PlanCardView for the rendering contract.
            var planItems: [TodoItem] = []
            var assistantTextBuffer = ""
            var rawLineCount = 0
            var inventoryCheck = BridgedMCPInventory(requiresBridge: hasIDEBridge, allowsComputerUse: allowNativeComputerUse)

            var threadConfig: [String: JSONValue]?
            var resumingThread = false

            func openThread(config: [String: JSONValue]? = nil) throws {
                threadConfig = config
                resumingThread = activeThreadId != nil
                let method = activeThreadId == nil ? "thread/start" : "thread/resume"
                var params = activeThreadId == nil
                    ? threadStartParams(threadId: nil, cwd: cwd, permissionMode: permissionMode, planMode: planMode,
                                        ideInstructions: ideInstructions, isEphemeral: isEphemeral)
                    : threadParams(threadId: activeThreadId, cwd: cwd)
                if toolRole == .mainAgent {
                    params["sandbox"] = .string("read-only")
                    // RxCode already owns the chat transcript. Resume the native
                    // session without serializing its full history back to us.
                    if resumingThread { params["excludeTurns"] = .bool(true) }
                }
                if allowNativeComputerUse && permissionMode == .bypassPermissions {
                    params["approvalPolicy"] = .string("on-request")
                }
                if let config { params["config"] = .object(config) }
                try Self.writeJSONLine(Self.request(id: 2, method: method, params: params), to: stdin)
            }

            func startTurn(_ resolvedID: String) throws {
                var params = turnParams(threadId: resolvedID, prompt: prompt, images: images, cwd: cwd,
                                        model: model, permissionMode: permissionMode, planMode: planMode, fastMode: fastMode)
                if isEphemeral { params["approvalPolicy"] = .string("never") }
                if toolRole == .mainAgent { Self.restrictToMainAgent(&params) }
                if allowNativeComputerUse && permissionMode == .bypassPermissions {
                    params["approvalPolicy"] = .string("on-request")
                }
                try Self.writeJSONLine(Self.request(id: 3, method: "turn/start", params: params), to: stdin)
                turnStarted = true
            }

            if cached != nil, let threadId {
                continuation.yield(.system(SystemEvent(subtype: "init", sessionId: threadId, tools: nil,
                                                      model: model, claudeCodeVersion: nil)))
                try startTurn(threadId)
            }

            for await line in lines {
                guard !Task.isCancelled else { break }
                rawLineCount += 1
                if rawLineCount == 1 {
                    let elapsed = Date().timeIntervalSince(turnReceivedAt)
                    logger.info("[CodexAppServer] first stdout line stream=\(streamId) after=\(String(format: "%.2f", elapsed), privacy: .public)s")
                }
                guard let object = Self.decodeObject(line) else { continue }

                if let id = Self.idString(object["id"]), object["method"] == nil {
                    func result(for method: String) throws -> JSONValue {
                        if let error = object["error"], error != .null {
                            let detail = error.objectValue?["message"]?.stringValue ?? error.stringValue ?? error.description
                            throw CodexError.startupFailed(method: method, directory: cwd, detail: detail)
                        }
                        guard let result = object["result"], !result.isNull else {
                            throw CodexError.startupFailed(method: method, directory: cwd, detail: "The app server returned no result.")
                        }
                        return result
                    }
                    switch id {
                    case "1":
                        _ = try result(for: "initialize")
                        try Self.writeJSONLine(Self.notification(method: "initialized", params: [:]), to: stdin)
                        if isolateMCP {
                            try Self.writeJSONLine(Self.request(id: 4, method: "config/read", params: ["cwd": .string(cwd)]), to: stdin)
                        } else {
                            try openThread()
                        }
                    case "4":
                        let effective = try result(for: "config/read")
                        let servers = effective["config"]?["mcp_servers"]?.objectValue ?? [:]
                        guard servers.allSatisfy({ (name, entry) in
                            (hasIDEBridge && name == "rxcode-ide") || entry["enabled"]?.boolValue == false
                        }), let config = Self.bridgedThreadConfig(from: effective["config"], requireBridge: hasIDEBridge) else {
                            throw Self.mcpStartupError(cwd, "The RxCode tool configuration is unavailable.")
                        }
                        try openThread(config: config)
                    case "2":
                        let method = resumingThread ? "thread/resume" : "thread/start"
                        if resumingThread, Self.isMissingRollout(object["error"]) {
                            // A thread whose first turn never started has no rollout
                            // on disk, so there is no history to resume. Start fresh.
                            logger.warning("[CodexAppServer] thread \(activeThreadId ?? "", privacy: .public) has no rollout; starting a new thread")
                            activeThreadId = nil
                            try openThread(config: threadConfig)
                            continue
                        }
                        let reply = try result(for: method)
                        guard let resolvedID = Self.threadId(from: reply) ?? activeThreadId, !resolvedID.isEmpty else {
                            throw CodexError.startupFailed(method: method, directory: cwd, detail: "The app server returned no thread ID.")
                        }
                        activeThreadId = resolvedID
                        continuation.yield(.system(SystemEvent(subtype: "init", sessionId: resolvedID, tools: nil,
                                                               model: model, claudeCodeVersion: nil)))
                        if isolateMCP {
                            try Self.writeJSONLine(Self.request(id: 5, method: "mcpServerStatus/list", params: [
                                "threadId": .string(resolvedID), "detail": .string("toolsAndAuthOnly")
                            ]), to: stdin)
                            continue
                        }
                        fallthrough
                    case "5":
                        guard let resolvedID = activeThreadId else { throw Self.mcpStartupError(cwd, "Missing thread ID.") }
                        if id == "5" {
                            let inventory = try result(for: "mcpServerStatus/list")
                            var params: [String: JSONValue] = ["threadId": .string(resolvedID), "detail": .string("toolsAndAuthOnly")]
                            switch try inventoryCheck.advance(after: inventory, cwd: cwd) {
                            case .nextPage(let cursor):
                                params["cursor"] = .string(cursor)
                                try Self.writeJSONLine(Self.request(id: 5, method: "mcpServerStatus/list", params: params), to: stdin)
                                continue
                            case .retry:
                                // Codex connects MCP servers asynchronously after
                                // thread/start; poll until the bridge settles.
                                try await Task.sleep(for: BridgedMCPInventory.retryDelay)
                                try Self.writeJSONLine(Self.request(id: 5, method: "mcpServerStatus/list", params: params), to: stdin)
                                continue
                            case .ready:
                                break
                            }
                        }
                        if !turnStarted { try startTurn(resolvedID) }
                    case "3":
                        _ = try result(for: "turn/start")
                    default:
                        await resolveSteerReply(streamId: streamId, id: id, response: object)
                    }
                    continue
                }

                if let method = object["method"]?.stringValue {
                    if let requestId = Self.idString(object["id"]) {
                        maySwitch = false
                        try await handleServerRequest(
                            requestId: requestId,
                            method: method,
                            object: object,
                            activeThreadId: activeThreadId,
                            permissionMode: permissionMode,
                            planMode: planMode,
                            toolRole: toolRole,
                            hasIDEBridge: hasIDEBridge && !isEphemeral,
                            allowsComputerUse: allowNativeComputerUse,
                            permissionServer: permissionServer,
                            stdin: stdin
                        )
                    } else {
                        let params = object["params"]?.objectValue ?? [:]
                        if method == "item/started" || method == "item/completed" {
                            if params["item"]?["type"]?.stringValue != "userMessage" { maySwitch = false }
                        } else if method.hasPrefix("item/") || method == "turn/plan/updated" {
                            maySwitch = false
                        }
                        if method == "error" || method == "turn/failed" || method == "turn/completed" {
                            let failure = Self.turnFailure(params)
                            if maySwitch, let failure, AgentFallback.isUnavailable(failure) {
                                continuation.yield(.user(UserMessage(toolUseId: nil, content: failure, isError: true)))
                                break
                            }
                            if method == "turn/failed" || params["turn"]?["status"]?.stringValue == "failed" {
                                if let failure {
                                    continuation.yield(.user(UserMessage(toolUseId: nil, content: failure, isError: true)))
                                }
                                break
                            }
                        }
                        if method == "item/started" || method == "item/completed",
                           let item = params["item"]?.objectValue, item["type"]?.stringValue == "userMessage",
                           let id = item["id"]?.stringValue, seenUserItems.insert(id).inserted {
                            let text = item["content"]?.arrayValue?.compactMap { $0["text"]?.stringValue }.joined(separator: "\n") ?? ""
                            continuation.yield(.user(UserMessage(toolUseId: nil, content: text, isError: false, isReplay: true)))
                        }
                        if isEphemeral, method == "item/started" || method == "item/completed",
                           params["item"]?.objectValue?["type"]?.stringValue == "agentMessage" {
                            // Keep message boundaries so a progress update doesn't run into a plan heading.
                            continuation.yield(.unknown(line))
                        }
                        switch method {
                        case "turn/started":
                            // `turn/steer` requires the live turn id as a
                            // precondition, and this notification is the only
                            // place the app server reports it.
                            if let activeThreadId, let turnId = Self.startedTurnId(from: params) {
                                await setActiveTurn(
                                    streamId: streamId,
                                    threadId: activeThreadId,
                                    turnId: turnId
                                )
                            }
                        case "turn/plan/updated":
                            if let items = TodoExtractor.parseCodexPlanUpdate(params: params) {
                                planItems = items
                            }
                        case "item/agentMessage/delta", "item/agent_message/delta":
                            if let text = Self.firstString(in: params, keys: ["delta", "text", "content"]) {
                                assistantTextBuffer += text
                            }
                        case "thread/tokenUsage/updated":
                            if let breakdowns = Self.tokenUsageBreakdowns(from: params) {
                                if usageBaseline == nil {
                                    usageBaseline = Self.usageDelta(from: breakdowns.last, to: breakdowns.total)
                                        ?? UsageInfo(inputTokens: 0, outputTokens: 0, cacheCreationInputTokens: 0, cacheReadInputTokens: 0)
                                }
                                latestTotalUsage = breakdowns.total
                            }
                        default:
                            break
                        }
                        await handleNotification(method: method, object: object, activeThreadId: activeThreadId, continuation: continuation)
                        if method == "turn/completed" || method == "turn/failed" {
                            await clearActiveTurn(streamId: streamId)
                            finalUsage = Self.usageInfo(from: object) ?? finalUsage
                            turnCompleted = method == "turn/completed"
                            if reusable, turnCompleted, turnStarted, let activeThreadId,
                               params["turn"]?["status"]?.stringValue == "completed" {
                                await keepAgentConnection(streamId: streamId, threadId: activeThreadId,
                                                          configuration: configuration, lines: lines)
                            }
                            if turnCompleted, planMode {
                                emitSynthesizedExitPlanMode(
                                    planItems: planItems,
                                    assistantText: assistantTextBuffer,
                                    continuation: continuation
                                )
                            }
                            break
                        }
                    }
                }
            }

            if finalUsage == nil, let usageBaseline, let latestTotalUsage {
                finalUsage = Self.usageDelta(from: usageBaseline, to: latestTotalUsage)
            }

            let sid = activeThreadId ?? ""
            let duration = Date().timeIntervalSince(startedAt) * 1000
            await finalize(streamId: streamId)
            continuation.yield(.result(ResultEvent(
                durationMs: duration,
                totalCostUsd: nil,
                sessionId: sid,
                isError: !turnCompleted,
                totalTurns: 1,
                usage: finalUsage,
                contextWindow: nil
            )))
        } catch {
            await appendStderr("\n\(error.localizedDescription)", streamId: streamId)
            let sid = activeThreadId ?? ""
            await finalize(streamId: streamId)
            continuation.yield(.result(ResultEvent(
                durationMs: nil,
                totalCostUsd: nil,
                sessionId: sid,
                isError: true,
                totalTurns: nil,
                usage: nil,
                contextWindow: nil
            )))
        }
        continuation.finish()
    }

    nonisolated static func turnFailure(_ params: [String: JSONValue]) -> String? {
        let error = params["turn"]?["error"] ?? params["error"]
        let detail = error?["additionalDetails"]?.stringValue
        let message = error?["message"]?.stringValue ?? error?.stringValue ?? params["message"]?.stringValue
        let info = error?["codexErrorInfo"]
        // Connection and stream errors carry the HTTP status inside the variant.
        let status = info?.objectValue?.values.compactMap { $0["httpStatusCode"]?.numberValue }.first
        let code = info?.stringValue ?? status.flatMap { Int(exactly: $0) }.map { "HTTP \($0)" }
        let parts = [message, detail, code].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    func handleNotification(
        method: String,
        object: [String: JSONValue],
        activeThreadId: String?,
        continuation: AsyncStream<StreamEvent>.Continuation
    ) {
        let params = object["params"]?.objectValue ?? [:]
        notificationMethodCounts[method, default: 0] += 1
        if notificationMethodCounts[method] == 1 {
            logger.info("[CodexAppServer] notification method=\(method, privacy: .public)")
        }

        let liveUsage = method == "thread/tokenUsage/updated"
            ? Self.liveTokenUsage(from: params)
            : nil
        if method == "thread/tokenUsage/updated" {
            let outputTokens = Self.tokenUsageOutputTokens(from: params) ?? 0
            let tokenUsage = Self.tokenUsageTokensUsed(from: params) ?? 0
            let tokenBudget = Self.tokenUsageTokenBudget(from: params) ?? 0
            logger.info("[CodexAppServer] tokenUsage.updated outputTokens=\(outputTokens) tokensUsed=\(tokenUsage) tokenBudget=\(tokenBudget) parsedOutput=\(liveUsage?.outputTokens ?? 0)")
            if liveUsage?.outputTokens ?? 0 == 0 {
                logger.info("[CodexAppServer] tokenUsage.payload \(JSONValue.object(params).description, privacy: .public)")
            }
        }
        if let usage = liveUsage ?? Self.usageInfo(from: object) {
            continuation.yield(.assistant(AssistantMessage(
                id: Self.usageMessageId(from: params, fallback: activeThreadId),
                role: "assistant",
                content: [],
                usage: usage
            )))
        }
        switch method {
        case "thread/started":
            let sid = Self.threadId(from: .object(params)) ?? activeThreadId
            continuation.yield(.system(SystemEvent(subtype: "init", sessionId: sid, tools: nil, model: nil, claudeCodeVersion: nil)))
        case "item/agentMessage/delta", "item/agent_message/delta":
            if let text = Self.firstString(in: params, keys: ["delta", "text", "content"]) {
                continuation.yield(.unknown(Self.claudeTextDelta(text)))
            }
        case "item/reasoning/textDelta",
             "item/reasoning/summaryTextDelta",
             "item/reasoning/summaryPartAdded":
            let text = Self.firstString(in: params, keys: ["delta", "text", "content", "summary"]) ?? ""
            continuation.yield(.unknown(Self.claudeThinkingDelta(text)))
        case "item/started":
            if let item = params["item"]?.objectValue ?? params["itemInfo"]?.objectValue {
                emitToolStart(item: item, continuation: continuation)
            }
        case "turn/plan/updated":
            if let items = TodoExtractor.parseCodexPlanUpdate(params: params) {
                let sessionId = Self.firstString(in: params, keys: ["threadId", "thread_id"]) ?? activeThreadId
                continuation.yield(.todoSnapshot(TodoSnapshotEvent(sessionId: sessionId, items: items)))
            }
        case "item/completed":
            if let item = params["item"]?.objectValue ?? params["itemInfo"]?.objectValue {
                emitToolCompletion(item: item, continuation: continuation)
            }
        case "error", "turn/failed":
            if let message = Self.firstString(in: params, keys: ["message", "error"]) {
                continuation.yield(.unknown(Self.claudeTextDelta(message)))
            }
        default:
            break
        }
    }

    func emitToolStart(item: [String: JSONValue], continuation: AsyncStream<StreamEvent>.Continuation) {
        guard let name = toolName(from: item), name != "message" else { return }
        let id = Self.firstString(in: item, keys: ["id", "itemId", "callId"]) ?? UUID().uuidString
        let input = Self.sanitizedToolInput(from: item)
        continuation.yield(.unknown(Self.claudeToolStart(id: id, name: name)))
        continuation.yield(.unknown(Self.claudeInputDelta(input)))
        continuation.yield(.unknown(Self.claudeContentBlockStop()))
    }

    func emitToolCompletion(item: [String: JSONValue], continuation: AsyncStream<StreamEvent>.Continuation) {
        guard let name = toolName(from: item), name != "message" else { return }
        let id = Self.firstString(in: item, keys: ["id", "itemId", "callId"]) ?? UUID().uuidString
        let input = Self.sanitizedToolInput(from: item)
        if !input.isEmpty {
            continuation.yield(.toolCallInput(id: id, input: input))
        }
        let output = Self.toolOutput(from: item)
        let statusLower = item["status"]?.stringValue?.lowercased()
        let isError = Self.toolValueIndicatesError(item["error"])
            || item["isError"]?.boolValue == true
            || Self.toolValueIndicatesError(item["failure"])
            || statusLower == "failed"
            || statusLower == "declined"
        continuation.yield(.user(UserMessage(toolUseId: id, content: output, isError: isError)))
        if !isError {
            let windows = ComputerUseMonitorWindow.observed(in: item)
            if !windows.isEmpty { continuation.yield(.computerUseWindows(windows)) }
        }
    }

    /// Synthesize a Claude-shaped `ExitPlanMode` tool call so `PlanCardView` can render
    /// an interactive accept/reject card at the end of a Codex plan-mode turn. Plan body
    /// is rendered from the latest `update_plan` steps; falls back to the assistant's
    /// final summary text if no plan steps were emitted.
    nonisolated func emitSynthesizedExitPlanMode(
        planItems: [TodoItem],
        assistantText: String,
        continuation: AsyncStream<StreamEvent>.Continuation
    ) {
        let stepsMarkdown = Self.planItemsMarkdown(planItems)
        let trimmedText = assistantText.trimmingCharacters(in: .whitespacesAndNewlines)
        let markdown: String
        if !stepsMarkdown.isEmpty {
            markdown = stepsMarkdown
        } else if !trimmedText.isEmpty {
            markdown = trimmedText
        } else {
            return
        }
        let id = "codex-plan-\(UUID().uuidString)"
        continuation.yield(.unknown(Self.claudeToolStart(id: id, name: "ExitPlanMode")))
        continuation.yield(.unknown(Self.claudeInputDelta(["plan": .string(markdown)])))
        continuation.yield(.unknown(Self.claudeContentBlockStop()))
    }

    static func planItemsMarkdown(_ items: [TodoItem]) -> String {
        guard !items.isEmpty else { return "" }
        return items.enumerated().map { index, item in
            let suffix: String
            switch item.status {
            case .completed: suffix = " *(completed)*"
            case .inProgress: suffix = " *(in progress)*"
            case .pending: suffix = ""
            }
            return "\(index + 1). \(item.content)\(suffix)"
        }.joined(separator: "\n")
    }

    nonisolated func handleServerRequest(
        requestId: String,
        method: String,
        object: [String: JSONValue],
        activeThreadId: String?,
        permissionMode: PermissionMode,
        planMode: Bool,
        toolRole: AgentToolRole = .direct,
        hasIDEBridge: Bool,
        allowsComputerUse: Bool = false,
        permissionServer: PermissionServer,
        stdin: FileHandle
    ) async throws {
        let params = object["params"]?.objectValue ?? [:]
        if toolRole == .mainAgent {
            switch method {
            case "item/commandExecution/requestApproval", "item/fileChange/requestApproval", "request/approval",
                 "item/permissions/requestApproval", "execCommandApproval", "applyPatchApproval":
                // Not a question for the user: commands and edits belong to helpers.
                try Self.writeJSONLine(Self.response(id: requestId, result: ["decision": .string("decline")]), to: stdin)
                return
            case "mcpServer/elicitation/request" where permissionMode == .bypassPermissions:
                // Bypass means no prompts. The read-only sandbox needs an approval
                // policy that asks, so RxCode answers for its own server.
                let server = Self.firstString(in: params, keys: ["serverName", "server_name", "server"])
                if allowsComputerUse && server == Self.computerUseServerName { break }
                let accepted = server == "rxcode-ide"
                try Self.writeJSONLine(Self.response(id: requestId, result: [
                    "action": .string(accepted ? "accept" : "decline"), "content": accepted ? .object([:]) : .null, "_meta": .null,
                ]), to: stdin)
                return
            default: break
            }
        }
        switch method {
        case "item/commandExecution/requestApproval",
             "item/fileChange/requestApproval",
             "request/approval":
            // Belt-and-suspenders: even though we set approvalPolicy on thread/start,
            // older codex versions may still escalate. Auto-accept only for Bypass.
            // Auto routes approvals to Codex's `auto_review` reviewer, so anything
            // that still reaches the client is something the reviewer handed back
            // and goes to the user.
            if !planMode, permissionMode == .bypassPermissions {
                try Self.writeJSONLine(Self.response(id: requestId, result: [
                    "decision": .string("accept")
                ]), to: stdin)
                return
            }
            let toolUseId = Self.permissionToolUseId(params: params, keys: ["itemId", "callId", "id"])
            let command = Self.firstString(in: params, keys: ["command", "cmd"])
            let toolName = command == nil ? "Edit" : "Bash"
            var input = params
            if let command { input["command"] = .string(command) }
            let decision = await permissionServer.requestDecision(
                toolUseId: toolUseId,
                sessionId: activeThreadId,
                toolName: toolName,
                toolInput: input,
                mode: permissionMode,
                agentReviewsAuto: true
            )
            let approved = decision == .allow || {
                if case .allowAlwaysCommand = decision { return true }
                if case .allowSessionTool = decision { return true }
                if case .allowAndSetMode = decision { return true }
                return false
            }()
            try Self.writeJSONLine(Self.response(id: requestId, result: [
                "decision": .string(approved ? "accept" : "reject")
            ]), to: stdin)
        case "userInput/request":
            let toolUseId = Self.permissionToolUseId(params: params, keys: ["itemId", "callId", "id"])
            let decision = await permissionServer.requestDecision(
                toolUseId: toolUseId,
                sessionId: activeThreadId,
                toolName: "AskUserQuestion",
                toolInput: params,
                mode: permissionMode,
                agentReviewsAuto: true
            )
            try Self.writeJSONLine(Self.response(id: requestId, result: [
                "decision": .string(decision == .allow ? "accept" : "reject")
            ]), to: stdin)
        case "mcpServer/elicitation/request":
            let toolUseId = Self.permissionToolUseId(params: params, keys: ["elicitationId", "elicitation_id"])
            let serverName = Self.firstString(in: params, keys: ["serverName", "server_name", "server"]) ?? "mcp"
            let request = params["request"]?.objectValue ?? params
            let meta = request["_meta"]?.objectValue
                ?? request["meta"]?.objectValue
                ?? params["_meta"]?.objectValue
                ?? params["meta"]?.objectValue
                ?? [:]
            let toolTitle = Self.firstString(in: meta, keys: ["tool_title", "toolTitle", "tool", "name"])
            let toolName = toolTitle.map { "mcp__\(serverName)__\($0)" } ?? "mcp__\(serverName)"
            var input = params
            if let message = Self.firstString(in: request, keys: ["message"]) {
                input["message"] = .string(message)
            }
            if let toolParams = meta["tool_params"] ?? meta["toolParams"] {
                input["tool_params"] = toolParams
            }

            let approved: Bool
            if hasIDEBridge, let name = Self.ideToolNameForApproval(params),
               IDEToolRegistry.toolNamesWithoutApproval.contains(name) {
                approved = true
            } else {
                let decision = await permissionServer.requestDecision(
                    toolUseId: toolUseId,
                    sessionId: activeThreadId,
                    toolName: toolName,
                    toolInput: input,
                    mode: permissionMode,
                    agentReviewsAuto: true
                )
                approved = Self.isApprovalDecision(decision)
            }
            try Self.writeJSONLine(Self.response(id: requestId, result: [
                "action": .string(approved ? "accept" : "decline"),
                "content": approved ? .object([:]) : .null,
                "_meta": .null,
            ]), to: stdin)
        default:
            try Self.writeJSONLine(Self.response(id: requestId, result: [:]), to: stdin)
        }
    }

    nonisolated static func ideToolNameForApproval(_ params: [String: JSONValue]) -> String? {
        let serverName = Self.firstString(in: params, keys: ["serverName", "server_name", "server"])
        let request = params["request"]?.objectValue ?? params
        let metadata = request["_meta"]?.objectValue ?? request["meta"]?.objectValue
            ?? params["_meta"]?.objectValue ?? params["meta"]?.objectValue ?? [:]
        guard serverName == "rxcode-ide",
              metadata["codex_approval_kind"]?.stringValue == "mcp_tool_call",
              metadata["codex_requires_user_input"]?.boolValue != true,
              metadata["codex_sensitive_action"]?.boolValue != true else { return nil }
        return metadata["tool_name"]?.stringValue
    }

    /// JSON-RPC request ids restart at 0 in every app-server process, so they
    /// must never key the shared permission queue: a stale entry from an earlier
    /// process would swallow the new request without showing any UI.
    static func permissionToolUseId(params: [String: JSONValue], keys: [String]) -> String {
        firstString(in: params, keys: keys) ?? "codex-request-\(UUID().uuidString)"
    }

    static func isApprovalDecision(_ decision: PermissionDecision) -> Bool {
        if decision == .allow { return true }
        if case .allowAlwaysCommand = decision { return true }
        if case .allowSessionTool = decision { return true }
        if case .allowAndSetMode = decision { return true }
        return false
    }
}
