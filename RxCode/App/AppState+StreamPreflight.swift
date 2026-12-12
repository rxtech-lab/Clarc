import Foundation
import os
import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI

extension AppState {
    /// Resolved, per-backend send-request fields produced by the pre-spawn
    /// preflight (MCP injection, ACP client spec, model split, background
    /// context) before dispatching through the unified backend protocol.
    struct StreamPreflight {
        var mcpClaudeConfigPath: String?
        var extraSystemPrompt: String?
        var mcpCodexOverrides: [String]
        var acpMCPServers: [JSONValue]
        var acpSpec: ACPClientSpec?
        var resolvedPrompt: String
        var resolvedModel: String?
        /// The turn's effort after checking it against the provider's own
        /// levels. Nil means "the agent's default" — either nothing was
        /// selected, or what was selected is not a level this agent accepts.
        var resolvedEffort: String?
        var resolvedSendMode: PermissionMode
        var earlyStream: AsyncStream<StreamEvent>?
        var ideBridgeCommand: MCPBridgeCommand?
        /// What the turn's provider must withhold.
        var toolPolicy: BackendToolPolicy = .unrestricted
        /// RxCode's tools for a provider in this process.
        var inProcessTools: BackendSendRequest.InProcessTools?
    }

    static func taskProgressPromptContext(for provider: AgentProvider, hasIDEBridge: Bool, planMode: Bool) -> String {
        let toolGuidance: String
        switch provider {
        case .flowcy:
            return ""
        case .claudeCode where !hasIDEBridge:
            toolGuidance = "Use Claude Code’s native todo tools, `TaskCreate` and `TaskUpdate` or `TodoWrite`, whichever is available."
        case .codex where planMode || !hasIDEBridge:
            toolGuidance = "Use Codex’s `update_plan` tool to track the checklist."
        case .localAgent where !hasIDEBridge:
            toolGuidance = "Use the native `todowrite` tool to track the checklist."
        case .acp where !hasIDEBridge:
            toolGuidance = "Use the client’s native todo or plan tool when available."
        case .claudeCode, .codex, .localAgent, .acp:
            let toolName = provider == .claudeCode ? "mcp__rxcode-ide__ide__set_todos" : "ide__set_todos"
            toolGuidance = """
            Use the RxCode IDE tool `\(toolName)` when available. Send the full `todos` array on every update \
            with `content` and `status` for each step. Use `pending`, `in_progress`, and `completed`.
            """
        }

        let ideQuestionTool = provider == .claudeCode ? IDEToolRegistry.qualifiedAskUserName : IDEToolRegistry.askUser.name
        let questionToolHint = hasIDEBridge ? "If the native question tool is unavailable, use `\(ideQuestionTool)` for questions. " : ""
        return """
        # Task progress

        When a task has more than two steps, create a short checklist before starting the work and keep it current. \
        Mark steps in progress when they start and completed when they are done. Keep one checklist and leave its \
        final status visible. \(toolGuidance)

        Continue authorized work within the current mode until the request is complete. If the user asks you to \
        stop, leave unfinished steps open and end with: \(TodoContinuation.waitingMessage)

        \(questionToolHint)\(TodoContinuation.userInputGuidance)
        """
    }

    /// A turn that ends at once with `message` as its error.
    static func failedStream(_ message: String, sessionId: String?) -> AsyncStream<StreamEvent> {
        AsyncStream { continuation in
            continuation.yield(.user(UserMessage(toolUseId: nil, content: message, isError: true)))
            continuation.yield(.result(ResultEvent(
                durationMs: nil, totalCostUsd: nil, sessionId: sessionId ?? "",
                isError: true, totalTurns: nil, usage: nil, contextWindow: nil
            )))
            continuation.finish()
        }
    }

    static func mcpMentionContext(in prompt: String, names: [String]) -> String {
        guard prompt.contains("@") else { return "" }
        let text = prompt as NSString
        let mentioned = MCPServerMentions(names: names).ranges(in: prompt).map { text.substring(with: $0).dropFirst() }
        guard !mentioned.isEmpty else { return "" }
        return "Use the appropriate tools from the MCP servers addressed in the user's request: "
            + Set(mentioned).sorted().joined(separator: ", ") + "."
    }

    static func projectMentionContext(for projectIDs: [UUID], projects: [Project]) -> String {
        guard !projectIDs.isEmpty else { return "" }
        let lookup = ScopedProjectLookup(
            scope: .macWorkspace,
            candidates: ProjectMentionCandidate.from(projects: projects)
        )
        return ProjectMentionMatcher.promptContext(
            for: projectIDs.map(\.uuidString),
            lookup: lookup
        ) ?? ""
    }

    /// Runs the expensive, independent pre-spawn work (memory lookup,
    /// IDE-MCP port allocation, skill-context resolution,
    /// session-start hooks) concurrently, then resolves the per-backend
    /// send-request fields. Reads `sessionKey` but never mutates it — the
    /// caller owns the `var sessionKey` used by the event loop.
    func resolveStreamPreflight(
        streamId: UUID,
        prompt: String,
        cwd: String,
        cliSessionId: String?,
        sessionKey: String,
        voiceCallKey: String? = nil,
        agentProvider: AgentProvider,
        model: String?,
        effort: String?,
        permissionMode: PermissionMode,
        registerMode: PermissionMode,
        projectId: UUID,
        includeIDEMCP: Bool,
        includePriorContext: Bool = true,
        referencedProjectIDs: [UUID] = [],
        streamStart: Date
    ) async -> StreamPreflight {
        #if DEBUG
        if reminderRecordingTake != nil {
            return StreamPreflight(mcpCodexOverrides: [], acpMCPServers: [], resolvedPrompt: prompt,
                                   resolvedModel: model, resolvedSendMode: permissionMode)
        }
        #endif
        let isGroupTurn = assignment(forTurn: streamId)?.job.projectGroupID != nil
        let groupTools = isGroupTurn ? GroupTurnTools(state: self, attempt: streamId) : nil
        let includeIDEMCP = includeIDEMCP && !isGroupTurn
        let includePriorContext = includePriorContext && !isGroupTurn
        // Chat and agent projects have no repository; their folder may not exist yet.
        if projectId == Project.globalChatID || isAgentProject(projectId) {
            do {
                try await Task.detached(priority: .userInitiated) {
                    try FileManager.default.createDirectory(atPath: cwd, withIntermediateDirectories: true)
                }.value
            } catch {
                let message = "Could not prepare the chat folder: \(error.localizedDescription)"
                return StreamPreflight(
                    mcpCodexOverrides: [], acpMCPServers: [], resolvedPrompt: prompt, resolvedModel: model,
                    resolvedEffort: nil, resolvedSendMode: permissionMode,
                    earlyStream: Self.failedStream(message, sessionId: cliSessionId)
                )
            }
        }
        sessionStates[sessionKey]?.memoryProjectID = projectId
        let toolRole = agentToolRole(forSession: sessionKey, turnID: streamId)
        if includeIDEMCP {
            let acpID = acpSelectionParts(for: model)?.clientId
                ?? sessionStates[sessionKey]?.acpClientId ?? selectedACPClientId
            let job = assignment(forTurn: streamId)?.job
            let profile = job?.targetAgentId ?? job?.agentId ?? agentContext(forSession: sessionKey)?.agent.id
            bindManagedMCP(sessionKey: sessionKey, projectID: projectId, provider: agentProvider,
                           acpClientID: acpID, profileID: profile)
        } else {
            managedMCPBindings[sessionKey] = nil
        }
        if agentProvider == .flowcy {
            let context = toolRole == .mainAgent ? agentPromptContext(
                projectId: projectId, sessionKey: sessionKey, provider: agentProvider,
                model: model, hasIDETools: false, resumesNativeSession: cliSessionId != nil
            ) : ""
            var tools = includeIDEMCP ? await managedMCPTools(sessionKey: sessionKey) : []
            if includeIDEMCP && toolRole == .mainAgent {
                tools.insert(IDEToolRegistry.agentSendEmailTool, at: 0)
            }
            let bridge: BackendSendRequest.InProcessTools? = tools.isEmpty ? nil : .init(tools: tools) { [weak self] name, arguments in
                guard let self else { throw CancellationError() }
                return try await self.ideHandleToolCall(name: name, arguments: arguments, sessionKey: sessionKey)
            }
            return StreamPreflight(
                mcpCodexOverrides: [], acpMCPServers: [],
                resolvedPrompt: Self.promptWithBackgroundContext([context], prompt: prompt), resolvedModel: model,
                resolvedEffort: nil, resolvedSendMode: permissionMode, toolPolicy: BackendToolPolicy(role: toolRole),
                inProcessTools: groupTools?.inProcess ?? bridge
            )
        }

        // Resolve per-backend send-request fields (MCP injection, ACP client
        // spec, model split) before dispatching through the unified protocol.
        var extraSystemPrompt: String? = nil
        var mcpCodexOverrides: [String] = []
        var acpMCPServers: [JSONValue] = []
        var acpSpec: ACPClientSpec? = nil
        var resolvedPrompt = prompt
        var resolvedModel: String? = model
        var resolvedSendMode: PermissionMode = permissionMode
        var earlyStream: AsyncStream<StreamEvent>? = nil

        func appendExtraSystemPrompt(_ context: String) {
            let trimmed = context.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            if let existing = extraSystemPrompt, !existing.isEmpty {
                extraSystemPrompt = "\(existing)\n\n\(trimmed)"
            } else {
                extraSystemPrompt = trimmed
            }
        }

        // Kick off the expensive, independent pre-spawn work concurrently.
        // Memory lookup, IDE-MCP port allocation, and
        // skill-context resolution all hop off MainActor and previously ran
        // stacked serially — pushing the first stream event well after the
        // user pressed send. Each `async let` starts immediately and is only
        // joined when its value is read below.
        //
        // Snapshot the MainActor flags into locals first: `async let` evaluates
        // the right-hand side in a nonisolated autoclosure, so it can't read
        // `memoryEnabled` / `memoryInjectEnabled` / `memoryMaxContextItems`
        // directly. The local `let` capture solves both isolation and the
        // "captured var" warning for `sessionKey`.
        let memoryActive = includePriorContext && memoryEnabled && memoryInjectEnabled
        let memoryLimit = memoryMaxContextItems
        let memoryMode = memoryRetrievalMode
        let memoryMinScore = memoryInjectionScoreThreshold
        let capturedSessionKey = sessionKey
        let memoryService = self.memoryService
        let marketplace = self.marketplace
        let ideMCPServer = self.ideMCPServer
        let shouldIncludeIDEMCP = includeIDEMCP
        let useGroupBridge = isGroupTurn && agentProvider != .flowcy && agentProvider != .localAgent

        func logPreflight(_ label: String, detail: String = "") {
            let elapsed = Date().timeIntervalSince(streamStart)
            if detail.isEmpty {
                logger.info("[Stream:UI] preflight \(label, privacy: .public) stream=\(streamId) after=\(String(format: "%.2f", elapsed), privacy: .public)s")
            } else {
                logger.info("[Stream:UI] preflight \(label, privacy: .public) stream=\(streamId) after=\(String(format: "%.2f", elapsed), privacy: .public)s \(detail, privacy: .public)")
            }
        }

        async let memoryHitsAsync = memoryActive
            ? await memoryService.search(
                prompt,
                projectId: projectId,
                limit: memoryLimit,
                minScore: memoryMinScore
            )
            : []
        let callTools = voiceCallKey != nil && toolRole == .mainAgent
            ? AgentVoiceTools(app: self, agentID: projectId) : nil
        let handler: (any IDEToolHandling)? = if let groupTools { groupTools } else { callTools }
        async let idePortAsync: UInt16? = useGroupBridge || (shouldIncludeIDEMCP && agentProvider != .localAgent)
            ? ideMCPServer.allocate(
                sessionKey: voiceCallKey ?? capturedSessionKey,
                capabilities: agentProvider.staticCapabilities,
                handler: handler,
                toolSessionKey: voiceCallKey == nil ? nil : capturedSessionKey
            )
            : nil
        async let skillContextAsync = shouldIncludeIDEMCP ? marketplace.promptContext(for: agentProvider) : ""
        async let codexSkillOverridesAsync: [String] = shouldIncludeIDEMCP && agentProvider == .codex
            ? await marketplace.codexConfigOverrides()
            : []

        let resolvedMemoryContext: String
        let memoryHitCount: Int
        if memoryActive {
            let hits = await memoryHitsAsync
            memoryHitCount = hits.count
            resolvedMemoryContext = memoryContextSystemPrompt(relatedHits: hits)
        } else {
            memoryHitCount = 0
            resolvedMemoryContext = ""
        }
        logPreflight(
            "memory",
            detail: "enabled=\(memoryActive) mode=\(memoryMode.title) minScore=\(String(format: "%.2f", memoryMinScore)) hits=\(memoryHitCount) contextChars=\(resolvedMemoryContext.count)"
        )

        let configuredPromptContext = Self.configuredPromptContext(
            global: UserDefaults.standard.string(forKey: "globalAgentPrompt"),
            project: projects.first(where: { $0.id == projectId })?.customPrompt
        )
        let allowsCodexComputerUse: Bool
        if agentProvider == .codex && shouldIncludeIDEMCP && permissionMode != .plan {
            if let owner = self.agentContext(forSession: sessionKey) ?? agentOwning(projectId: projectId) {
                allowsCodexComputerUse = owner.agent.computerUse.resolvedDriver(provider: .codex, model: model) == .native
            } else {
                allowsCodexComputerUse = toolRole == .direct
            }
        } else {
            allowsCodexComputerUse = false
        }
        // Identity, personality, memory, jobs and tools of an Agents-tab agent.
        let agentContext = isGroupTurn ? "" : agentPromptContext(
            projectId: projectId, sessionKey: sessionKey, provider: agentProvider,
            model: model, hasIDETools: shouldIncludeIDEMCP,
            // A thread whose model or provider changed starts a fresh native
            // session; the agent then gets the recent messages replayed.
            resumesNativeSession: cliSessionId != nil || agentProvider == .flowcy,
            forVoiceCall: voiceCallKey != nil,
            allowsCodexComputerUse: allowsCodexComputerUse
        )

        // The IDE-MCP port is provider-agnostic at allocation time — the
        // bridge command is built from the port. Per-backend MCP config
        // writes still happen serially after this since they consume the
        // bridge, but they no longer block memory or skill resolution.
        let idePort = await idePortAsync
        let bridge = idePort.map { IDEMCPServer.bridgeCommand(forPort: $0) }
        logPreflight(
            "ideMCP",
            detail: "enabled=\(shouldIncludeIDEMCP) port=\(idePort.map(String.init) ?? "<nil>")"
        )
        if (shouldIncludeIDEMCP && agentProvider == .codex || useGroupBridge), bridge == nil {
            return StreamPreflight(
                mcpCodexOverrides: [], acpMCPServers: [], resolvedPrompt: prompt, resolvedModel: model,
                resolvedSendMode: permissionMode,
                earlyStream: Self.failedStream("Could not start the RxCode MCP bridge. Restart RxCode and retry.", sessionId: cliSessionId)
            )
        }
        let briefingContext = includePriorContext ? projectBriefingSystemPrompt(projectId: projectId, canFetchDetails: bridge != nil) : ""
        logPreflight("projectBriefing", detail: "contextChars=\(briefingContext.count)")
        let skillContext = bridge != nil ? await skillContextAsync : ""
        logPreflight("skillContext", detail: "chars=\(skillContext.count)")
        // Session-start hooks fire once, only for a brand-new thread (no resumed
        // CLI session). Their stdout is injected into this turn's agent context
        // alongside the briefing and memory context, and the status
        // cards inserted by UserAddedHook persist via the `.result` save.
        //
        // Project-new-chat hooks update passive banners and are driven by the
        // visible chat views. Keep them out of this preflight path: awaiting
        // network-backed banner checks here delays the first backend event.
        var hookStartContext = ""
        if includePriorContext, cliSessionId == nil, let project = projects.first(where: { $0.id == projectId }) {
            hookStartContext = await hookManager.dispatchSessionStart(
                SessionStartPayload(project: project, sessionKey: sessionKey)
            ).combinedOutput
            logPreflight("hooksStart", detail: "contextChars=\(hookStartContext.count)")
        }

        let mcpClaudeConfigPath = agentProvider == .claudeCode
            ? await mcp.writeClaudeConfig(projectPath: cwd, bridgeCommand: bridge, role: toolRole)
            : nil
        var taskProgressContext = isGroupTurn ? "" : Self.taskProgressPromptContext(
            for: agentProvider,
            hasIDEBridge: bridge != nil && (agentProvider != .claudeCode || mcpClaudeConfigPath != nil),
            planMode: permissionMode == .plan
        )
        if !isGroupTurn, let messageID = sessionStates[sessionKey]?.messages.last(where: { $0.role == .user })?.id {
            let path = ThreadTemporaryFiles().workspace(for: messageID).path
            taskProgressContext += """


            For disposable build, test and scratch files, create `\(path)` only if needed and use it instead of loose /tmp paths. \
            RxCode can move this folder to Trash after the turn. Keep deliverables and persistent files elsewhere.
            """
        }
        let extensionContext = bridge != nil && extensionDevelopmentWorkspaces[streamId] != nil
            ? "For a native RxCode workspace service extension, use ide__create_extension, edit the generated Swift source, then use ide__reload_extension and ide__test_extension to check its response. Repeat reload and test after each source change."
            : ""
        let scope = managedMCPScope(sessionKey: sessionKey)
        let records = if let scope { await mcp.agentRecords(agentID: scope.agentID, projectPath: scope.projectPath) } else { [MCPServerRecord]() }
        let toolPolicy = BackendToolPolicy(role: toolRole, allowsCodexComputerUse: allowsCodexComputerUse)
        let assignmentContext = isGroupTurn ? "" : assignmentPromptContext(
            turnID: streamId, provider: agentProvider, sessionKey: sessionKey,
            hasIDETools: bridge != nil || (agentProvider == .localAgent && shouldIncludeIDEMCP)
        )
        let mentionNames = records.map(\.name) + (bridge == nil ? [] : ["rxcode-ide"])
        let mentionContext = agentProvider == .codex && !shouldIncludeIDEMCP
            ? "" : Self.mcpMentionContext(in: prompt, names: mentionNames)
        let projectMentionContext = Self.projectMentionContext(for: referencedProjectIDs, projects: projects)
        let codexAndACPContext = [
            agentContext, assignmentContext, mentionContext, projectMentionContext, taskProgressContext, extensionContext, skillContext, configuredPromptContext, briefingContext, resolvedMemoryContext, hookStartContext,
        ]
        switch agentProvider {
        case .claudeCode:
            logPreflight("claudeMCP", detail: "hasConfig=\(mcpClaudeConfigPath != nil)")
            appendExtraSystemPrompt(agentContext)
            appendExtraSystemPrompt(assignmentContext)
            appendExtraSystemPrompt(mentionContext)
            appendExtraSystemPrompt(projectMentionContext)
            appendExtraSystemPrompt(taskProgressContext)
            if mcpClaudeConfigPath != nil { appendExtraSystemPrompt(extensionContext) }
            appendExtraSystemPrompt(configuredPromptContext)
            appendExtraSystemPrompt(briefingContext)
            appendExtraSystemPrompt(resolvedMemoryContext)
            appendExtraSystemPrompt(hookStartContext)
            appendExtraSystemPrompt(skillContext)
        case .codex:
            mcpCodexOverrides = await mcp.codexConfigOverrides(
                projectPath: cwd,
                bridgeCommand: bridge,
                disableAllServers: !shouldIncludeIDEMCP && !useGroupBridge,
                role: toolRole
            )
            if !shouldIncludeIDEMCP {
                mcpCodexOverrides += ["--disable", "plugins"]
            }
            logPreflight(
                "codexMCP",
                detail: "args=\(mcpCodexOverrides.count) disabledAll=\(!shouldIncludeIDEMCP)"
            )
            let codexSkillOverrides = await codexSkillOverridesAsync
            logPreflight("codexSkillOverrides", detail: "args=\(codexSkillOverrides.count)")
            mcpCodexOverrides += codexSkillOverrides
            resolvedPrompt = Self.promptWithBackgroundContext(codexAndACPContext, prompt: resolvedPrompt)
            resolvedSendMode = registerMode
        case .flowcy:
            break // Handled before local preflight.
        case .localAgent:
            // The harness renders one system prompt per turn, so background
            // context goes there rather than into the user's message.
            appendExtraSystemPrompt(agentContext)
            appendExtraSystemPrompt(assignmentContext)
            if localModels.model(id: resolvedModel)?.studioKind.isStudio == false {
                appendExtraSystemPrompt(mentionContext)
                appendExtraSystemPrompt(projectMentionContext)
                appendExtraSystemPrompt(taskProgressContext)
                appendExtraSystemPrompt(extensionContext)
            }
            appendExtraSystemPrompt(configuredPromptContext)
            appendExtraSystemPrompt(briefingContext)
            appendExtraSystemPrompt(resolvedMemoryContext)
            appendExtraSystemPrompt(hookStartContext)
            appendExtraSystemPrompt(skillContext)
            resolvedSendMode = registerMode
            if !localModels.isAvailable {
                earlyStream = AsyncStream<StreamEvent> { c in
                    c.yield(.user(UserMessage(
                        toolUseId: nil,
                        content: "No local model is installed. Download one in Settings → Agent → RxCode Agent.",
                        isError: true
                    )))
                    c.yield(.result(ResultEvent(
                        durationMs: nil, totalCostUsd: nil,
                        sessionId: cliSessionId ?? "",
                        isError: true, totalTurns: nil, usage: nil, contextWindow: nil
                    )))
                    c.finish()
                }
            }
        case .acp:
            acpMCPServers = await mcp.acpMCPServers(
                projectPath: cwd,
                bridgeCommand: bridge,
                role: toolRole
            )
            logPreflight("acpMCP", detail: "servers=\(acpMCPServers.count)")
            resolvedPrompt = Self.promptWithBackgroundContext(codexAndACPContext, prompt: resolvedPrompt)
            // `model` may be a composite `<clientId>::<model>` key (from the picker)
            // or a bare model id (from a per-session override).
            let split = acpSelectionParts(for: model)
            let resolvedClientId = split?.clientId
                ?? sessionStates[sessionKey]?.acpClientId
                ?? selectedACPClientId
            resolvedModel = split?.model ?? model
            resolvedSendMode = registerMode
            let spec = acpClients.first { $0.id == resolvedClientId && $0.enabled }
            let isUninstalling = antigravityUninstallInProgress && spec.map(Self.isOfficialAntigravityClient) == true
            if let spec, !isUninstalling {
                acpSpec = spec
                sessionStates[sessionKey]?.acpClientId = spec.id
            } else {
                if spec == nil {
                    logger.error("[ACP] no enabled client for id=\(resolvedClientId, privacy: .public)")
                }
                let message = isUninstalling
                    ? "Antigravity CLI is being uninstalled."
                    : "No ACP client configured. Add one in Settings → Agent."
                earlyStream = AsyncStream<StreamEvent> { c in
                    c.yield(.user(UserMessage(
                        toolUseId: nil,
                        content: message,
                        isError: true
                    )))
                    c.yield(.result(ResultEvent(
                        durationMs: nil, totalCostUsd: nil,
                        sessionId: cliSessionId ?? "",
                        isError: true, totalTurns: nil, usage: nil, contextWindow: nil
                    )))
                    c.finish()
                }
            }
        }

        return StreamPreflight(
            mcpClaudeConfigPath: mcpClaudeConfigPath,
            extraSystemPrompt: extraSystemPrompt,
            mcpCodexOverrides: mcpCodexOverrides,
            acpMCPServers: acpMCPServers,
            acpSpec: acpSpec,
            resolvedPrompt: resolvedPrompt,
            resolvedModel: resolvedModel,
            // The single guard for every send path — foreground, queued,
            // cross-project and MCP-driven turns all funnel through here.
            resolvedEffort: await sanitizedEffort(
                effort, for: agentProvider,
                model: acpSpec.map { "\($0.id)::\(resolvedModel ?? "")" } ?? resolvedModel
            ),
            resolvedSendMode: resolvedSendMode,
            earlyStream: earlyStream,
            ideBridgeCommand: bridge.map { MCPBridgeCommand(command: $0.command, args: $0.args) },
            toolPolicy: toolPolicy,
            inProcessTools: groupTools == nil && agentProvider == .localAgent && shouldIncludeIDEMCP
                ? await inProcessAgentTools(sessionKey: sessionKey, role: toolRole, handler: callTools) : groupTools?.inProcess
        )
    }
}
