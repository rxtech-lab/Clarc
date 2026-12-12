import Foundation
import struct RxAgentSDK.CodexClient
import RxCodeCore
import os

actor CodexAppServer {
    enum CodexError: LocalizedError {
        case binaryNotFound
        case versionCheckFailed(String)
        case spawnFailed(String)
        case startupFailed(method: String, directory: String, detail: String)
        case rateLimitsFailed(String)
        case loginFailed(String)
        case logoutFailed(String)

        var errorDescription: String? {
            switch self {
            case .binaryNotFound:
                return "Could not find the codex CLI binary."
            case .versionCheckFailed(let detail):
                return "Version check failed: \(detail)"
            case .spawnFailed(let detail):
                return "Failed to spawn codex app-server: \(detail)"
            case let .startupFailed(method, directory, detail):
                return "Codex \(method) failed in \(directory): \(detail)"
            case .rateLimitsFailed(let detail):
                return detail
            case .loginFailed(let detail):
                return "Codex sign-in failed: \(detail)"
            case .logoutFailed(let detail):
                return "Codex sign-out failed: \(detail)"
            }
        }
    }

    struct RunningProcess {
        let process: Process
        let stdin: FileHandle

        func close() {
            try? stdin.close()
            if process.isRunning { process.terminate() }
        }
    }

    struct ActiveTurn {
        let threadId: String
        let turnId: String
    }

    struct CodexRateLimitWindow {
        let percent: Double
        let resetsAt: Date?
        let durationMinutes: Int?
    }

    let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.claudework",
        category: "CodexAppServer"
    )
    private(set) var modelFastModeDefaults: [String: Bool] = [:]
    private(set) var modelReasoningLevels: [String: [ReasoningLevel]] = [:]
    var running: [UUID: RunningProcess] = [:]
    /// Thread + turn id for each stream whose turn is currently accepting
    /// steering input. Present between `turn/started` and `turn/completed`;
    /// its absence is what makes `steer` decline rather than write into a
    /// turn the app server has already closed.
    var activeTurns: [UUID: ActiveTurn] = [:]
    private var nextSteerRequestID = 100
    var accountGeneration = 0
    var idleAgents: [String: AgentConnection] = [:]
    var pendingSteerReplies: [UUID: [String: CheckedContinuation<Bool, Never>]] = [:]
    var stderrBuffers: [UUID: String] = [:]
    var notificationMethodCounts: [String: Int] = [:]
    /// Reference to the permission server for in-band permission requests.
    /// Wired once at app init; the `AgentBackend.send(_:)` adapter pulls it
    /// from here so callers don't have to pass it on every turn.
    weak var permissionServer: PermissionServer?

    private let executableURL: URL?

    init(executableURL: URL? = nil) {
        self.executableURL = executableURL
    }

    deinit {
        for idle in idleAgents.values {
            idle.expiry.cancel()
            idle.handles.close()
        }
    }

    func setPermissionServer(_ server: PermissionServer) {
        self.permissionServer = server
    }

    func rootPid(for streamId: UUID) -> Int32? {
        guard let proc = running[streamId]?.process, proc.isRunning else { return nil }
        return proc.processIdentifier
    }

    func setActiveTurn(streamId: UUID, threadId: String, turnId: String) {
        activeTurns[streamId] = ActiveTurn(threadId: threadId, turnId: turnId)
    }

    func clearActiveTurn(streamId: UUID) {
        activeTurns.removeValue(forKey: streamId)
    }

    /// Deliver extra user input to a turn that is still running.
    ///
    /// The app server exposes `turn/steer` for exactly this, so unlike an
    /// interrupt-and-resend the thread keeps its context and the agent folds
    /// the new instruction into the work already in flight. `expectedTurnId` is
    /// a precondition the server checks: if the turn ended between the lookup
    /// and the write, it rejects the request rather than misapplying it to
    /// whatever turn came next.
    ///
    /// Waits for the server's reply. The caller can send the message in a new
    /// turn if the server rejects it or the stream closes before confirmation.
    func steer(streamId: UUID, prompt: String) async -> Bool {
        guard let turn = activeTurns[streamId], let stdin = running[streamId]?.stdin else {
            logger.info("[CodexAppServer] steer declined, no live turn stream=\(streamId)")
            return false
        }
        let params: JSONValue = .object([
            "threadId": .string(turn.threadId),
            "expectedTurnId": .string(turn.turnId),
            "input": .array([.object([
                "type": .string("text"),
                "text": .string(prompt),
            ])]),
        ])
        let requestID = nextSteerRequestID
        nextSteerRequestID += 1
        return await withCheckedContinuation { reply in
            do {
                try Self.writeJSONLine(Self.request(id: requestID, method: "turn/steer", params: params), to: stdin)
                pendingSteerReplies[streamId, default: [:]][String(requestID)] = reply
            } catch {
                logger.warning("[CodexAppServer] steer failed stream=\(streamId): \(error.localizedDescription)")
                reply.resume(returning: false)
            }
        }
    }

    func resolveSteerReply(streamId: UUID, id: String, response: [String: JSONValue]) {
        guard let reply = pendingSteerReplies[streamId]?.removeValue(forKey: id) else { return }
        let turnID = response["result"]?["turnId"]?.stringValue
        let accepted = (response["error"] == nil || response["error"] == .null)
            && turnID != nil && turnID == activeTurns[streamId]?.turnId
        if !accepted {
            logger.info("[CodexAppServer] steer declined by the app server stream=\(streamId)")
        }
        reply.resume(returning: accepted)
    }

    static var candidatePaths: [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return [
            AgentRuntimeInstaller.executablePath(for: .codex),
            "/opt/homebrew/bin/codex",
            "/usr/local/bin/codex",
            "\(home)/.local/bin/codex",
            "\(home)/.npm-global/bin/codex",
            "\(home)/.nvm/versions/node",
        ]
    }

    func findCodexBinary() async -> String? {
        if let executableURL { return executableURL.path }
        let fm = FileManager.default
        for path in Self.candidatePaths {
            if path.hasSuffix("/node") {
                if let found = findNvmCodexBinary(root: path) { return found }
                continue
            }
            let resolved = (path as NSString).resolvingSymlinksInPath
            if fm.fileExists(atPath: resolved) && fm.isExecutableFile(atPath: path) {
                logger.info("Found codex binary at \(path, privacy: .public)")
                return path
            }
        }

        do {
            let output = try await runShellCommand("/usr/bin/which", arguments: ["codex"])
            let path = output.trimmingCharacters(in: .whitespacesAndNewlines)
            if !path.isEmpty, fm.isExecutableFile(atPath: path) {
                logger.info("Found codex binary on PATH at \(path, privacy: .public)")
                return path
            }
        } catch {
            logger.warning("PATH lookup failed while locating codex: \(error.localizedDescription)")
        }
        return nil
    }

    func checkVersion() async throws -> String {
        guard let binary = await findCodexBinary() else { throw CodexError.binaryNotFound }
        let output = try await runShellCommand(binary, arguments: ["--version"])
        let version = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !version.isEmpty else { throw CodexError.versionCheckFailed("Empty version output") }
        return version
    }

    func fetchModels() async -> [AgentModel] {
        guard let binary = await findCodexBinary() else { return [] }
        return await CodexClient(binaryPath: binary).availableModels().map {
            AgentModel(provider: .codex, id: $0.id, displayName: $0.displayName,
                       description: $0.modelDescription ?? "")
        }
    }

    func send(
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
        mcpConfigOverrides: [String] = [],
        toolRole: AgentToolRole = .direct,
        allowsComputerUse: Bool = false,
        hasFallbackModel: Bool = false,
        permissionServer: PermissionServer
    ) -> AsyncStream<StreamEvent> {
        AsyncStream<StreamEvent> { continuation in
            let task = Task.detached { [weak self] in
                guard let self else {
                    continuation.finish()
                    return
                }
                await self.runTurn(
                    streamId: streamId,
                    prompt: prompt,
                    images: images,
                    cwd: cwd,
                    threadId: threadId,
                    model: model,
                    fastMode: fastMode,
                    permissionMode: permissionMode,
                    planMode: planMode,
                    isEphemeral: isEphemeral,
                    mcpConfigOverrides: mcpConfigOverrides,
                    toolRole: toolRole,
                    allowsComputerUse: allowsComputerUse,
                    hasFallbackModel: hasFallbackModel,
                    permissionServer: permissionServer,
                    continuation: continuation
                )
            }
            continuation.onTermination = { reason in
                guard case .cancelled = reason else { return }
                task.cancel()
                Task { await self.finalize(streamId: streamId) }
            }
        }
    }

    func finalize(streamId: UUID) {
        clearActiveTurn(streamId: streamId)
        if let pending = pendingSteerReplies.removeValue(forKey: streamId) {
            for reply in pending.values { reply.resume(returning: false) }
        }
        running.removeValue(forKey: streamId)?.close()
    }

    func cancel(streamId: UUID) {
        finalize(streamId: streamId)
    }

    func consumeStderr(for streamId: UUID) -> String? {
        let value = stderrBuffers.removeValue(forKey: streamId)
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed?.isEmpty == false ? trimmed : nil
    }
}

enum AppStateModelFormatter {
    nonisolated static func codexDisplayName(_ model: String) -> String {
        model
            .replacingOccurrences(of: "-", with: " ")
            .split(separator: " ")
            .map { part in
                part.uppercased().hasPrefix("GPT") ? part.uppercased() : part.capitalized
            }
            .joined(separator: " ")
    }
}

// MARK: - AgentBackend Conformance

extension CodexAppServer: AgentBackend {
    nonisolated var provider: AgentProvider { .codex }
    nonisolated var staticCapabilities: CapabilitySet { AgentProvider.codex.staticCapabilities }

    /// The app server exposes `turn/steer`; whether a given turn is still open
    /// to it is decided per-call in `steer`.
    nonisolated var supportsSteering: Bool { true }

    /// What `model_reasoning_effort` accepts — a different set from Claude's,
    /// which is why the picker asks the backend instead of using one list.
    func availableReasoningLevels() async -> [ReasoningLevel] {
        guard let binary = await findCodexBinary(),
              let output = try? await runShellCommand(binary, arguments: ["debug", "models"]),
              let catalog = Self.decodeJSONValue(output) else { return [] }
        modelFastModeDefaults = Self.fastModeDefaults(fromCatalog: catalog)
        let entries = Self.reasoningLevels(fromCatalog: catalog)
        modelReasoningLevels = Dictionary(entries, uniquingKeysWith: { first, _ in first })
        var seen = Set<String>()
        return entries.flatMap { $0.1 }.filter { seen.insert($0.id).inserted }
    }

    static func fastModeDefaults(fromCatalog catalog: JSONValue) -> [String: Bool] {
        var result: [String: Bool] = [:]
        for model in catalog["models"]?.arrayValue ?? [] {
            guard let id = model["slug"]?.stringValue, !id.isEmpty,
                  model["visibility"]?.stringValue != "hidden" else { continue }
            let tiers = model["service_tiers"]?.arrayValue
            let supported = tiers?.contains { $0["id"]?.stringValue == "priority" }
                ?? (model["additional_speed_tiers"]?.arrayValue?.contains(.string("fast")) == true)
            if supported { result[id] = model["default_service_tier"]?.stringValue == "priority" }
        }
        return result
    }

    static func reasoningLevels(fromCatalog catalog: JSONValue) -> [(String, [ReasoningLevel])] {
        var entries: [(String, [ReasoningLevel])] = []
        for model in catalog.objectValue?["models"]?.arrayValue ?? [] {
            guard let fields = model.objectValue, fields["visibility"]?.stringValue != "hidden",
                  let modelID = fields["slug"]?.stringValue else { continue }
            var levels: [ReasoningLevel] = []
            var seen = Set<String>()
            for option in fields["supported_reasoning_levels"]?.arrayValue ?? [] {
                guard let value = option.objectValue, let id = value["effort"]?.stringValue,
                      !id.isEmpty, seen.insert(id).inserted else { continue }
                levels.append(ReasoningLevel(id: id, displayName: id.capitalized,
                                             levelDescription: value["description"]?.stringValue))
            }
            entries.append((modelID, levels))
        }
        return entries
    }

    /// Codex takes its reasoning effort as a config override rather than a
    /// flag. Nil (the picker's "Auto") emits nothing, leaving whatever the
    /// user's `~/.codex/config.toml` sets.
    ///
    static func effortOverrides(_ effort: String?) -> [String] {
        guard let effort, !effort.isEmpty, effort.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else {
            return []
        }
        return ["-c", "model_reasoning_effort=\"\(effort)\""]
    }

    func send(_ request: BackendSendRequest) -> AsyncStream<StreamEvent> {
        guard let permissionServer else {
            logger.error("[Codex] send called before setPermissionServer wired")
            return AsyncStream<StreamEvent> { c in
                c.yield(.user(UserMessage(
                    toolUseId: nil,
                    content: "Codex backend not initialized (missing permission server).",
                    isError: true
                )))
                c.yield(.result(ResultEvent(
                    durationMs: nil, totalCostUsd: nil,
                    sessionId: request.sessionId ?? request.clientSessionKey,
                    isError: true, totalTurns: nil, usage: nil, contextWindow: nil
                )))
                c.finish()
            }
        }
        return send(
            streamId: request.streamId,
            prompt: request.prompt,
            images: request.images,
            cwd: request.cwd,
            threadId: request.sessionId,
            model: request.model,
            fastMode: request.fastMode,
            permissionMode: request.permissionMode,
            planMode: request.planMode,
            isEphemeral: request.isEphemeral,
            mcpConfigOverrides: request.mcpCodexOverrides + Self.effortOverrides(request.effort),
            toolRole: request.toolPolicy.role,
            allowsComputerUse: request.toolPolicy.allowsCodexComputerUse,
            hasFallbackModel: request.hasFallbackModel,
            permissionServer: permissionServer
        )
    }
}
