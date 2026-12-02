import Foundation
import RxCodeCore
import Network
import os

// MARK: - PermissionServer

/// An actor that runs a local HTTP server using NWListener to receive
/// PreToolUse hook requests from the Claude CLI and hold connections
/// open until the UI responds with allow/deny.
actor PermissionServer {

    // MARK: - Constants

    private static let basePort: UInt16 = 19836
    private static let maxPort: UInt16 = 19846
    /// Upper bound on simultaneously-valid hook tokens. Each CLI launch mints one;
    /// the oldest is evicted past this cap — generous enough that no realistic
    /// number of concurrent agents ever loses a still-live token.
    private static let maxValidRunTokens = 64

    // MARK: - Properties

    private var listener: NWListener?
    private(set) var port: UInt16 = PermissionServer.basePort
    private let appSecret = UUID().uuidString
    /// Hook tokens currently accepted on the `/hook/pre-tool-use` path. Each CLI
    /// subprocess gets its own (see `mintRunToken`), so spawning a new agent never
    /// invalidates the hook URL of an agent already running. Ordered oldest-first;
    /// bounded by `maxValidRunTokens`.
    private var validRunTokens: [String] = []
    private let logger = Logger(subsystem: "com.claudework", category: "PermissionServer")

    /// Resolved outcome for a pending hook: the permission decision plus an optional
    /// `updatedInput` payload (used by AskUserQuestion to inject answers) and an
    /// optional reason override (used by Reject-with-feedback on the plan card).
    private struct DecisionOutcome: Sendable {
        let decision: PermissionDecision
        let updatedInput: JSONValue?
        let reasonOverride: String?
    }

    /// toolUseId → the continuations and routing context for that request.
    /// On CLI retry, multiple continuations may accumulate under the same toolUseId.
    private struct Pending {
        var continuations: [CheckedContinuation<DecisionOutcome, Never>]
        let request: PermissionRequest
        let autoApproveReadOnlyBash: Bool
        /// Populated by `respondAskUserQuestion` so the hook response can carry back
        /// the user's answer as `updatedInput`.
        var updatedInput: JSONValue?
        /// Populated by `denyWithReason` so the hook response carries the user's
        /// improvement feedback back to the model as `permissionDecisionReason`.
        var reasonOverride: String?
    }
    private var pending: [String: Pending] = [:]

    /// In-memory only; cleared on `stop()`.
    private var sessionToolAllows: Set<String> = []

    /// `nil` means the on-disk allowlist hasn't been loaded yet. `[:]` means loaded but empty.
    private var bashCmdAllows: [String: Set<String>]?

    private struct SessionContext: Sendable {
        let projectKey: String
        var mode: PermissionMode
    }
    private var sessionRegistry: [String: SessionContext] = [:]
    /// The `permissionMode` each Claude CLI session reported in its `system/init`
    /// event, keyed by CLI session id. Tells native auto mode (`auto`) apart from a
    /// CLI that fell back to Manual because auto mode is unavailable.
    private var claudeCLIModes: [String: String] = [:]

    /// Safe: CLI tool names are alphanumeric (`Bash`, `Edit`, `mcp__server__name`).
    private static func sessionToolKey(sid: String, tool: String) -> String {
        let scope = ComputerUsePresentation.recognizes(tool) ? "__computer_use__" : tool
        return "\(sid)::\(scope)"
    }

    /// Subscribers observe each newly queued request.
    private var subscribers: [UUID: AsyncStream<PermissionRequest>.Continuation] = [:]

    // MARK: - Init

    init() {}

    // MARK: - Subscription

    func subscribe() -> (token: UUID, stream: AsyncStream<PermissionRequest>) {
        let token = UUID()
        let stream = AsyncStream<PermissionRequest> { continuation in
            self.subscribers[token] = continuation
            for entry in pending.values where !Self.isExitPlanModeTool(entry.request.toolName) {
                continuation.yield(entry.request)
            }
            continuation.onTermination = { [weak self] _ in
                Task { await self?.unsubscribe(token: token) }
            }
        }
        return (token, stream)
    }

    func unsubscribe(token: UUID) {
        subscribers.removeValue(forKey: token)?.finish()
    }

    private func broadcast(_ request: PermissionRequest) {
        for continuation in subscribers.values {
            continuation.yield(request)
        }
    }

    // MARK: - Lifecycle

    /// Start the TCP listener, auto-incrementing the port on conflict.
    func start() async throws {
        for candidatePort in Self.basePort...Self.maxPort {
            do {
                let params = NWParameters.tcp
                params.allowLocalEndpointReuse = true
                params.requiredInterfaceType = .loopback
                let l = try NWListener(using: params, on: NWEndpoint.Port(rawValue: candidatePort)!)
                self.port = candidatePort
                self.listener = l

                // Use a detached task to handle state updates since NWListener
                // callbacks are on an internal queue.
                let serverPort = candidatePort
                let logger = self.logger

                l.stateUpdateHandler = { [weak l] state in
                    switch state {
                    case .ready:
                        logger.info("PermissionServer listening on port \(serverPort)")
                    case .failed(let error):
                        logger.error("Listener failed: \(error.localizedDescription)")
                        l?.cancel()
                    default:
                        break
                    }
                }

                l.newConnectionHandler = { [weak self] connection in
                    guard let self else { return }
                    Task { await self.handleConnection(connection) }
                }

                l.start(queue: .global(qos: .userInitiated))
                logger.info("Attempting to listen on port \(serverPort)")
                return
            } catch {
                logger.warning("Port \(candidatePort) unavailable, trying next…")
                continue
            }
        }
        throw PermissionServerError.noAvailablePort
    }

    /// Stop the listener and deny all pending requests.
    func stop() {
        listener?.cancel()
        listener = nil

        for (id, entry) in pending {
            logger.info("Denying \(entry.continuations.count) pending request(s) for \(id) on server stop")
            for continuation in entry.continuations {
                continuation.resume(returning: DecisionOutcome(decision: .deny, updatedInput: nil, reasonOverride: nil))
            }
        }
        pending.removeAll()
        for continuation in subscribers.values {
            continuation.finish()
        }
        subscribers.removeAll()
        sessionRegistry.removeAll()
        sessionToolAllows.removeAll()
        validRunTokens.removeAll()
        bashCmdAllows = nil
    }

    // MARK: - Public API

    /// Called by the UI when the user answers an AskUserQuestion prompt.
    /// Stores the updated tool input (questions + answers) and resolves the pending hook as allow.
    func respondAskUserQuestion(toolUseId: String, updatedInput: JSONValue) async {
        pending[toolUseId]?.updatedInput = updatedInput
        await respond(toolUseId: toolUseId, decision: .allow)
    }

    /// Called by the UI when the user makes a decision.
    ///
    /// Returns the ids of *other* pending requests that the decision also resolved —
    /// e.g. "Allow this tool for the session" approves every queued call of that tool
    /// in the same session, so the UI must drop them from its queue instead of asking again.
    @discardableResult
    func respond(toolUseId: String, decision: PermissionDecision) async -> [String] {
        let resolved = await resolve(toolUseId: toolUseId, promptID: nil, decision: decision)
        return resolved.dropFirst().map(\.id)
    }

    /// A desktop or mobile button can outlive its prompt. Only the first decision
    /// for this exact request can grant access or dispatch a decision hook.
    func respond(to request: PermissionRequest, decision: PermissionDecision) async -> [PermissionRequest] {
        await resolve(toolUseId: request.id, promptID: request.promptID, decision: decision)
    }

    private func resolve(toolUseId: String, promptID: UUID?, decision: PermissionDecision) async -> [PermissionRequest] {
        guard var entry = pending[toolUseId], promptID == nil || entry.request.promptID == promptID else { return [] }
        pending.removeValue(forKey: toolUseId)
        let request = entry.request

        let resolved: PermissionDecision
        switch decision {
        case .allowSessionTool:
            if let sid = request.sessionId {
                sessionToolAllows.insert(Self.sessionToolKey(sid: sid, tool: request.toolName))
                logger.info("Session-allowed tool \(request.toolName) for \(sid.prefix(8))")
            } else {
                logger.warning("allowSessionTool without sessionId for \(toolUseId) — falling back to allow")
            }
            resolved = .allow

        case .allowAlwaysCommand(let command):
            if let sid = request.sessionId,
               let projectKey = sessionRegistry[sid]?.projectKey {
                await loadBashAllowlistIfNeeded()
                bashCmdAllows?[projectKey, default: []].insert(command)
                await persistBashAllowlist()
                logger.info("Persisted Bash command for project \(projectKey.suffix(40)): \(command)")
            } else {
                logger.warning("allowAlwaysCommand without sid/project for \(toolUseId) — falling back to allow")
            }
            resolved = .allow

        case .allowAndSetMode(let newMode):
            if let sid = request.sessionId, var ctx = sessionRegistry[sid] {
                ctx.mode = newMode
                sessionRegistry[sid] = ctx
                logger.info("Session \(sid.prefix(8)) mode → \(newMode.rawValue) (allowAndSetMode)")
            } else {
                logger.warning("allowAndSetMode without registered session for \(toolUseId) — falling back to allow")
            }
            resolved = .allow

        case .denyWithReason(let reason):
            entry.reasonOverride = reason
            resolved = .deny

        case .allow, .deny:
            resolved = decision
        }

        let outcome = DecisionOutcome(
            decision: resolved,
            updatedInput: entry.updatedInput,
            reasonOverride: entry.reasonOverride
        )
        for continuation in entry.continuations {
            continuation.resume(returning: outcome)
        }

        guard resolved == .allow, decision != .allow else { return [request] }
        let siblings = await resolveNewlyAutoApprovedPending()
        return [request] + siblings
    }

    /// Deny every request still waiting for this session, so a cancelled turn
    /// doesn't leave entries behind that later requests could collide with.
    /// Returns the ids that were resolved so the UI can drop them.
    @discardableResult
    func cancelPending(sessionId: String) -> [String] {
        cancelPending(sessionIDs: [sessionId]).map(\.id)
    }

    func cancelPending(sessionIDs: Set<String>) -> [PermissionRequest] {
        let requests = pending.values.map(\.request).filter { $0.sessionId.map(sessionIDs.contains) == true }
        for request in requests {
            guard let entry = pending.removeValue(forKey: request.id) else { continue }
            logger.info("Denying pending \(request.toolName) \(request.id): turn cancelled")
            let outcome = DecisionOutcome(decision: .deny, updatedInput: nil, reasonOverride: nil)
            for continuation in entry.continuations {
                continuation.resume(returning: outcome)
            }
        }
        return requests
    }

    /// After a broad grant, approve every still-pending request the grant now covers.
    private func resolveNewlyAutoApprovedPending() async -> [PermissionRequest] {
        var resolved: [PermissionRequest] = []
        for (id, entry) in pending {
            let request = entry.request
            guard let reason = await autoApproveReason(
                sessionId: request.sessionId,
                toolName: request.toolName,
                toolInput: request.toolInput,
                autoApproveReadOnlyBash: entry.autoApproveReadOnlyBash
            ) else { continue }
            // Re-check: the entry may have been resolved while awaiting the allowlist load.
            guard pending[id]?.request.promptID == request.promptID,
                  let entry = pending.removeValue(forKey: id) else { continue }
            logger.info("Auto-resolving queued \(request.toolName) \(id): \(reason)")
            let outcome = DecisionOutcome(decision: .allow, updatedInput: entry.updatedInput, reasonOverride: nil)
            for continuation in entry.continuations {
                continuation.resume(returning: outcome)
            }
            resolved.append(request)
        }
        return resolved
    }

    /// Reuses the same permission UI/decision queue for non-Claude transports
    /// such as Codex app-server JSON-RPC requests.
    func requestDecision(
        toolUseId: String,
        sessionId: String?,
        toolName: String,
        toolInput: [String: JSONValue],
        mode: PermissionMode?,
        autoApproveReadOnlyBash: Bool = true,
        agentReviewsAuto: Bool = false,
        reviewNote: String? = nil
    ) async -> PermissionDecision {
        // Honor grants the user already made ("Allow this tool for the session",
        // "Always allow this command", auto mode) so non-Claude transports don't
        // re-prompt for every call.
        if pending[toolUseId] == nil,
           let reason = await autoApproveReason(sessionId: sessionId, toolName: toolName, toolInput: toolInput,
                                                autoApproveReadOnlyBash: autoApproveReadOnlyBash,
                                                agentReviewsAuto: agentReviewsAuto) {
            logger.info("Auto-approved \(toolName) \(toolUseId): \(reason)")
            return .allow
        }
        let request = PermissionRequest(
            id: toolUseId,
            toolName: toolName,
            toolInput: toolInput,
            runToken: "",
            streamPermissionMode: mode,
            sessionId: sessionId,
            reviewNote: reviewNote
        )
        let outcome = await withTaskCancellationHandler {
            await waitForDecision(request, autoApproveReadOnlyBash: autoApproveReadOnlyBash)
        } onCancel: {
            Task { await self.respond(to: request, decision: .deny) }
        }
        return outcome.decision
    }

    /// Desktop commands run in a real shell. Ask and Accept Edits require an explicit
    /// grant for the command. Consult the live session mode for changes between calls.
    func requestDesktopShellDecision(id: String, sessionId: String, command: String, mode: PermissionMode) async -> PermissionDecision {
        let effectiveMode = sessionRegistry[sessionId]?.mode ?? mode
        switch effectiveMode {
        case .auto, .bypassPermissions: return .allow
        case .plan: return .deny
        case .default, .acceptEdits:
            return await withTaskCancellationHandler {
                await requestDecision(toolUseId: id, sessionId: sessionId, toolName: "Bash", toolInput: ["command": .string(command)],
                                      mode: effectiveMode, autoApproveReadOnlyBash: false)
            } onCancel: {
                Task { await self.respond(toolUseId: id, decision: .deny) }
            }
        }
    }

    /// Surface an `AskUserQuestion`-shaped prompt for transports that are not a
    /// CLI hook (the `ide__ask_user` polyfill). Never auto-approved. Returns the
    /// `{questions, answers}` payload once the user answers, or nil when skipped.
    func requestAskUserAnswers(
        toolUseId: String,
        sessionId: String?,
        toolInput: [String: JSONValue]
    ) async -> JSONValue? {
        let request = PermissionRequest(
            id: toolUseId,
            toolName: "AskUserQuestion",
            toolInput: toolInput,
            runToken: "",
            streamPermissionMode: nil,
            sessionId: sessionId
        )
        let outcome = await withTaskCancellationHandler {
            await waitForDecision(request)
        } onCancel: {
            Task { await self.respond(to: request, decision: .deny) }
        }
        guard outcome.decision == .allow else { return nil }
        return outcome.updatedInput
    }

    /// Idempotent.
    func registerSession(sid: String, projectKey: String, mode: PermissionMode) async {
        await loadBashAllowlistIfNeeded()
        sessionRegistry[sid] = SessionContext(projectKey: projectKey, mode: mode)
    }

    /// Record the permission mode a Claude CLI process actually started in
    /// (from its `system/init` event).
    func recordClaudeCLIPermissionMode(sid: String, mode: String) {
        claudeCLIModes[sid] = mode
    }

    /// True when a Claude hook call should get no decision so the CLI's own auto
    /// mode classifier judges it. Needs Auto selected in RxCode and the CLI really
    /// running in `auto`. Plan approval, questions, and computer control still
    /// come to RxCode.
    func defersToClaudeAutoMode(sessionId: String?, toolName: String) -> Bool {
        guard let sid = sessionId,
              sessionRegistry[sid]?.mode == .auto,
              claudeCLIModes[sid] == PermissionMode.auto.rawValue else { return false }
        return !Self.isExitPlanModeTool(toolName)
            && toolName != "AskUserQuestion"
            && !ComputerUsePresentation.recognizes(toolName)
    }

    // MARK: - Auto-approve

    /// Determines whether the request should be auto-approved. Returns a reason string if approved, or nil otherwise.
    ///
    /// `agentReviewsAuto` is true when the agent judges Auto mode itself (Claude's
    /// classifier, Codex's `auto_review`, an ACP agent's own auto mode). Then a
    /// request that still reaches RxCode is one the agent wants a person to see,
    /// so Auto does not approve it here.
    private func autoApproveReason(sessionId: String?, toolName: String, toolInput: [String: JSONValue],
                                   autoApproveReadOnlyBash: Bool = true,
                                   agentReviewsAuto: Bool = false) async -> String? {
        // Computer control requires an explicit session grant, even in Auto mode.
        if ComputerUsePresentation.recognizes(toolName) {
            guard let sid = sessionId,
                  sessionToolAllows.contains(Self.sessionToolKey(sid: sid, tool: toolName)) else { return nil }
            return "Computer use confirmed for this session"
        }

        // Auto mode short-circuit: when the session is registered as `.auto`, resolve every hook
        // as allow without surfacing UI. This is the contract for "Auto" in the permission dropdown
        // and for the plan-card "Accept + auto-approve" button.
        // ExitPlanMode and AskUserQuestion are excluded so the user always sees the plan card
        // / question card and makes a choice — auto-approving AskUserQuestion would let the CLI
        // proceed with no answer injected, defeating the tool's purpose.
        if !agentReviewsAuto,
           let sid = sessionId,
           sessionRegistry[sid]?.mode == .auto,
           !Self.isExitPlanModeTool(toolName),
           toolName != "AskUserQuestion" {
            return "Auto-approve mode"
        }

        if let sid = sessionId,
           sessionToolAllows.contains(Self.sessionToolKey(sid: sid, tool: toolName)) {
            return "Tool allowed for session by user"
        }

        if toolName == "Bash",
           let command = toolInput["command"]?.stringValue {
            if autoApproveReadOnlyBash && BashSafety.isSafeReadOnly(command: command) {
                return "Safe read-only command"
            }
            await loadBashAllowlistIfNeeded()
            if let sid = sessionId,
               let projectKey = sessionRegistry[sid]?.projectKey,
               bashCmdAllows?[projectKey]?.contains(command) == true {
                return "Bash command allowlisted for this project"
            }
        }

        return nil
    }

    // MARK: - Hook Settings

    /// Mint a fresh run token and register it as valid. Each CLI subprocess gets
    /// its own, so spawning a new agent never invalidates the hook URL of an agent
    /// that is already running. Evicts the oldest token past `maxValidRunTokens`.
    private func mintRunToken() -> String {
        let token = UUID().uuidString
        validRunTokens.append(token)
        if validRunTokens.count > Self.maxValidRunTokens {
            validRunTokens.removeFirst(validRunTokens.count - Self.maxValidRunTokens)
        }
        return token
    }

    /// Generate the hook settings JSON that should be passed to `claude --settings`.
    private func generateHookSettings(runToken: String) -> String {
        let url = "http://127.0.0.1:\(port)/hook/pre-tool-use/\(appSecret)/\(runToken)"
        let settings: [String: Any] = [
            "hooks": [
                "PreToolUse": [
                    [
                        "matcher": "^(Bash|Edit|Write|MultiEdit|AskUserQuestion|ExitPlanMode|exit_plan_mode|mcp__.*)$",
                        "hooks": [
                            [
                                "type": "http",
                                "url": url,
                                "timeout": 300
                            ]
                        ]
                    ]
                ]
            ]
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys]),
              let json = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return json
    }

    /// Mint a fresh run token, write hook settings to a temporary file, return its path.
    func writeHookSettingsFile() throws -> String {
        let json = generateHookSettings(runToken: mintRunToken())
        let tempDir = FileManager.default.temporaryDirectory
        let filePath = tempDir.appendingPathComponent("claudework-hooks-\(UUID().uuidString).json")
        try json.write(to: filePath, atomically: true, encoding: .utf8)
        return filePath.path
    }

    // MARK: - Connection Handling

    /// Handle a single inbound TCP connection.
    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: .global(qos: .userInitiated))
        Task {
            do {
                let rawRequest = try await readHTTPRequest(connection)
                let (method, path, body) = try parseHTTPRequest(rawRequest)

                guard method == "POST" else {
                    await sendHTTPResponse(connection, status: "405 Method Not Allowed", body: #"{"error":"method not allowed"}"#)
                    return
                }

                // Validate path: /hook/pre-tool-use/{appSecret}/{runToken}
                let components = path.split(separator: "/").map(String.init)
                guard components.count == 4,
                      components[0] == "hook",
                      components[1] == "pre-tool-use",
                      components[2] == appSecret,
                      validRunTokens.contains(components[3]) else {
                    logger.warning("Invalid path or secret: \(path)")
                    await sendHTTPResponse(connection, status: "403 Forbidden", body: #"{"error":"invalid path"}"#)
                    return
                }

                // Parse the JSON body.
                guard let bodyData = body.data(using: .utf8) else {
                    await sendHTTPResponse(connection, status: "400 Bad Request", body: #"{"error":"invalid body"}"#)
                    return
                }

                let hookRequest = try JSONDecoder().decode(HookRequestBody.self, from: bodyData)

                // Native Claude auto mode: return no decision so the CLI's classifier
                // decides. A hook "allow" would resolve before the classifier runs and
                // turn Auto into Bypass.
                if defersToClaudeAutoMode(sessionId: hookRequest.sessionId, toolName: hookRequest.toolName) {
                    await sendHTTPResponse(connection, status: "200 OK", body: "{}")
                    return
                }

                // Auto chosen but the CLI is not in native auto mode. Outside plan mode
                // that means auto mode is unavailable (the CLI fell back to Manual) or
                // the user switched to Auto mid-turn: ask the user rather than approve
                // everything. Plan mode keeps auto-approving hook-matched tools.
                let cliMode = hookRequest.sessionId.flatMap { claudeCLIModes[$0] }
                if let autoReason = await autoApproveReason(
                    sessionId: hookRequest.sessionId,
                    toolName: hookRequest.toolName,
                    toolInput: hookRequest.toolInput,
                    agentReviewsAuto: cliMode != PermissionMode.plan.rawValue
                ) {
                    try await sendHookResponse(connection, decision: "allow", reason: autoReason)
                    return
                }

                let streamMode = hookRequest.sessionId.flatMap { sessionRegistry[$0]?.mode }
                let permissionRequest = PermissionRequest(
                    id: hookRequest.toolUseId,
                    toolName: hookRequest.toolName,
                    toolInput: hookRequest.toolInput,
                    runToken: components[3],
                    streamPermissionMode: streamMode,
                    sessionId: hookRequest.sessionId
                )

                let outcome = await waitForDecision(permissionRequest)

                let allowed = outcome.decision == .allow
                // For deny-with-feedback we pass the user's improvement text as the hook's
                // `permissionDecisionReason` so the CLI can hand it back to the model.
                let defaultReason = allowed ? "User approved" : "User denied"
                try await sendHookResponse(
                    connection,
                    decision: allowed ? "allow" : "deny",
                    reason: outcome.reasonOverride ?? defaultReason,
                    updatedInput: outcome.updatedInput
                )

            } catch {
                logger.error("Error handling connection: \(error.localizedDescription)")
                await sendHTTPResponse(connection, status: "500 Internal Server Error", body: #"{"error":"internal error"}"#)
            }
        }
    }

    /// Wait for a UI decision. The pending entry persists indefinitely until the
    /// user responds via `respond(...)` (or the listener is torn down in `stop()`).
    /// The first requester emits to the UI stream; CLI retries — issued every time the
    /// CLI's own HTTP hook timeout expires — join the same entry by appending another
    /// continuation, so the eventual answer reaches whichever HTTP connection is live.
    private func waitForDecision(
        _ request: PermissionRequest,
        autoApproveReadOnlyBash: Bool = true
    ) async -> DecisionOutcome {
        guard !Task.isCancelled else { return DecisionOutcome(decision: .deny, updatedInput: nil, reasonOverride: nil) }
        let toolUseId = request.id
        return await withCheckedContinuation { continuation in
            if var entry = pending[toolUseId] {
                // A retry can share the decision only with the original tool and session.
                guard entry.request.sessionId == request.sessionId, entry.request.toolName == request.toolName else {
                    continuation.resume(returning: DecisionOutcome(decision: .deny, updatedInput: nil, reasonOverride: nil))
                    return
                }
                entry.continuations.append(continuation)
                pending[toolUseId] = entry
            } else {
                pending[toolUseId] = Pending(
                    continuations: [continuation],
                    request: request,
                    autoApproveReadOnlyBash: autoApproveReadOnlyBash,
                    updatedInput: nil,
                    reasonOverride: nil
                )
                if !Self.isExitPlanModeTool(request.toolName) { broadcast(request) }
            }
        }
    }

    private static func isExitPlanModeTool(_ toolName: String) -> Bool {
        let normalized = toolName.lowercased()
        return normalized == "exitplanmode" || normalized == "exit_plan_mode"
    }

    private func sendHookResponse(
        _ connection: NWConnection,
        decision: String,
        reason: String,
        updatedInput: JSONValue? = nil
    ) async throws {
        let body = HookResponseBody(
            hookSpecificOutput: .init(
                hookEventName: "PreToolUse",
                permissionDecision: decision,
                permissionDecisionReason: reason,
                updatedInput: updatedInput
            )
        )
        let data = try JSONEncoder().encode(body)
        let json = String(data: data, encoding: .utf8) ?? "{}"
        await sendHTTPResponse(connection, status: "200 OK", body: json)
    }

    // MARK: - Bash Allowlist Persistence

    private static var bashAllowlistURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport.appendingPathComponent("RxCode").appendingPathComponent("bash_allowlist.json")
    }

    private func loadBashAllowlistIfNeeded() async {
        guard bashCmdAllows == nil else { return }
        let url = Self.bashAllowlistURL
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: [String]].self, from: data) else {
            bashCmdAllows = [:]
            return
        }
        let loaded = decoded.mapValues(Set.init)
        bashCmdAllows = loaded
        logger.info("Loaded Bash allowlist for \(loaded.count) project(s)")
    }

    private func persistBashAllowlist() async {
        guard let snapshot = bashCmdAllows?.mapValues({ Array($0).sorted() }) else { return }
        let url = Self.bashAllowlistURL
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let data = try JSONEncoder().encode(snapshot)
            try data.write(to: url, options: .atomic)
        } catch {
            logger.error("Failed to persist Bash allowlist: \(error.localizedDescription)")
        }
    }

    // MARK: - TCP / HTTP Helpers

    /// Read raw bytes from the connection until we have a complete HTTP request.
    private func readHTTPRequest(_ connection: NWConnection) async throws -> Data {
        var buffer = Data()
        let headerEnd = Data("\r\n\r\n".utf8)

        // Phase 1: Read until we find the end of headers.
        while !buffer.contains(headerEnd) {
            let chunk = try await readChunk(connection, maxLength: 8192)
            guard !chunk.isEmpty else { throw PermissionServerError.connectionClosed }
            buffer.append(chunk)
        }

        // Phase 2: If there's a Content-Length, read the body too.
        guard let headerRange = buffer.range(of: headerEnd) else {
            throw PermissionServerError.malformedRequest
        }
        let headerData = buffer[buffer.startIndex..<headerRange.lowerBound]
        let headerString = String(data: headerData, encoding: .utf8) ?? ""
        let contentLength = parseContentLength(from: headerString)

        if contentLength > 0 {
            let bodyStart = headerRange.upperBound
            let bodyBytesRead = buffer.count - buffer.distance(from: buffer.startIndex, to: bodyStart)
            var remaining = contentLength - bodyBytesRead
            while remaining > 0 {
                let chunk = try await readChunk(connection, maxLength: min(remaining, 8192))
                guard !chunk.isEmpty else { throw PermissionServerError.connectionClosed }
                buffer.append(chunk)
                remaining -= chunk.count
            }
        }

        return buffer
    }

    /// Read a single chunk from the connection.
    private func readChunk(_ connection: NWConnection, maxLength: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: maxLength) { data, _, _, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let data {
                    continuation.resume(returning: data)
                } else {
                    continuation.resume(returning: Data())
                }
            }
        }
    }

    /// Parse the HTTP request into method, path, and body.
    private func parseHTTPRequest(_ data: Data) throws -> (method: String, path: String, body: String) {
        let headerEnd = Data("\r\n\r\n".utf8)
        guard let headerRange = data.range(of: headerEnd) else {
            throw PermissionServerError.malformedRequest
        }

        let headerData = data[data.startIndex..<headerRange.lowerBound]
        let bodyData = data[headerRange.upperBound...]

        guard let headerString = String(data: headerData, encoding: .utf8) else {
            throw PermissionServerError.malformedRequest
        }

        let lines = headerString.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            throw PermissionServerError.malformedRequest
        }

        // "POST /hook/pre-tool-use/{secret}/{token} HTTP/1.1"
        let parts = requestLine.split(separator: " ", maxSplits: 2).map(String.init)
        guard parts.count >= 2 else {
            throw PermissionServerError.malformedRequest
        }

        let method = parts[0]
        let path = parts[1]
        let body = String(data: bodyData, encoding: .utf8) ?? ""

        return (method, path, body)
    }

    /// Extract Content-Length from raw headers string.
    private func parseContentLength(from headers: String) -> Int {
        for line in headers.components(separatedBy: "\r\n") {
            let lower = line.lowercased()
            if lower.hasPrefix("content-length:") {
                let value = line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
                return Int(value) ?? 0
            }
        }
        return 0
    }

    /// Send a complete HTTP response and close the connection.
    private func sendHTTPResponse(_ connection: NWConnection, status: String, body: String) async {
        let bodyData = Data(body.utf8)
        let response = [
            "HTTP/1.1 \(status)",
            "Content-Type: application/json",
            "Content-Length: \(bodyData.count)",
            "Connection: close",
            "",
            ""
        ].joined(separator: "\r\n")

        var payload = Data(response.utf8)
        payload.append(bodyData)

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            connection.send(content: payload, completion: .contentProcessed { _ in
                connection.cancel()
                continuation.resume()
            })
        }
    }
}

// MARK: - Data Extension

private extension Data {
    nonisolated func contains(_ other: Data) -> Bool {
        range(of: other) != nil
    }
}
