import Darwin
import Foundation
import os
import RxAgentClients
import RxCodeCore

// MARK: - AntigravityService

/// Manages the official Google Antigravity CLI (`agy`) directly via
/// `--input-format stream-json --output-format stream-json`, matching the
/// process lifecycle and stdin steering model of `ClaudeCodeServer`.
actor AntigravityService {
    var streamPGIDs: [UUID: pid_t] = [:]
    var trackedDescendants: [UUID: Set<pid_t>] = [:]
    var descendantTrackers: [UUID: Task<Void, Never>] = [:]
    var stdinHandles: [UUID: FileHandle] = [:]
    var stderrBuffers: [UUID: String] = [:]
    var binaryPathOverride: String?

    var cachedShellPath: String?
    var cachedShellPathSource: String?

    let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.claudework",
        category: "AntigravityService"
    )

    static let defaultReasoningLevels: [ReasoningLevel] = .levels(["low", "medium", "high", "xhigh"])

    enum AntigravityError: LocalizedError {
        case binaryNotFound
        case spawnFailed(String)
        case commandFailed(String)

        var errorDescription: String? {
            switch self {
            case .binaryNotFound:
                return "Could not find the Google Antigravity CLI (`agy`). Install it in Settings → Agent."
            case .spawnFailed(let detail):
                return "Failed to spawn agy process: \(detail)"
            case .commandFailed(let detail):
                return detail
            }
        }
    }

    init(binaryPathOverride: String? = nil) {
        self.binaryPathOverride = binaryPathOverride
    }

    func rootPid(for streamId: UUID) -> Int32? {
        streamPGIDs[streamId]
    }

    // MARK: - Discovery & Environment

    func resolvedShellPath() async -> String {
        let loginShellPath = await ShellPathResolver.shared.current()
        if let cached = cachedShellPath, cachedShellPathSource == loginShellPath {
            return cached
        }

        var paths: [String] = []
        var seen = Set<String>()
        func add(_ entry: String) {
            let trimmed = entry.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { return }
            paths.append(trimmed)
        }

        if let loginShellPath {
            for component in loginShellPath.split(separator: ":") { add(String(component)) }
        }

        let home = FileManager.default.homeDirectoryForCurrentUser.path
        for dir in [
            "\(home)/.local/bin",
            "/opt/homebrew/bin",
            "/opt/homebrew/sbin",
            "/usr/local/bin",
            "\(home)/.npm-global/bin",
        ] { add(dir) }

        if let existing = ProcessInfo.processInfo.environment["PATH"] {
            for component in existing.split(separator: ":") { add(String(component)) }
        }

        let combined = paths.joined(separator: ":")
        cachedShellPath = combined
        cachedShellPathSource = loginShellPath
        return combined
    }

    func resolvedEnvironment() async -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = await resolvedShellPath()
        return env
    }

    func findBinary() async -> String? {
        if let override = binaryPathOverride, FileManager.default.isExecutableFile(atPath: override) {
            return override
        }
        let env = await resolvedEnvironment()
        if let official = await AntigravityRuntime.shared.discoverOfficialCLI(environment: env),
           FileManager.default.isExecutableFile(atPath: official.executablePath) {
            return official.executablePath
        }
        let path = env["PATH"] ?? ""
        for dir in path.split(separator: ":") {
            let candidate = "\(dir)/agy"
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    // MARK: - Argument Building

    static func buildArguments(
        sessionId: String?,
        model: String?,
        effort: String?,
        permissionMode: PermissionMode,
        isEphemeral: Bool = false
    ) -> [String] {
        var args: [String] = [
            "--input-format", "stream-json",
            "--output-format", "stream-json",
        ]

        switch permissionMode {
        case .plan:
            args += ["--mode", "plan"]
        case .acceptEdits:
            args += ["--mode", "accept-edits"]
        case .auto:
            args += ["--mode", "auto"]
        case .bypassPermissions:
            args.append("--dangerously-skip-permissions")
        case .default:
            break
        }

        if let normalizedModel = AntigravityStreamParser.normalizedModelID(model) {
            args += ["--model", normalizedModel]
            let split = AntigravityStreamParser.splitModelEffortVariant(id: normalizedModel)
            if split.effort == nil,
               let effort = effort?.trimmingCharacters(in: .whitespacesAndNewlines),
               !effort.isEmpty, effort != "auto" {
                args += ["--effort", effort]
            }
        } else if let effort = effort?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !effort.isEmpty, effort != "auto" {
            args += ["--effort", effort]
        }

        if let sessionId, !sessionId.isEmpty, !isEphemeral {
            args += ["--conversation", sessionId]
        }

        return args
    }

    static func userInputPayload(prompt: String) -> [String: Any] {
        [
            "event": "user",
            "message": [
                "content": prompt
            ]
        ]
    }

    // MARK: - Model Catalog & One-Shot

    func fetchModelCatalog() async throws -> AntigravityModelCatalog {
        guard let binary = await findBinary() else {
            throw AntigravityError.binaryNotFound
        }
        let output = try await runCommand(
            executable: binary,
            arguments: ["--output-format", "json", "models"],
            cwd: FileManager.default.homeDirectoryForCurrentUser.path
        )
        return AntigravityStreamParser.parseModelCatalog(from: output)
    }

    func runOneShot(prompt: String, cwd: String, model: String? = nil) async throws -> String {
        guard let binary = await findBinary() else {
            throw AntigravityError.binaryNotFound
        }
        var args = ["-p=\(prompt)", "--output-format", "json"]
        if let normalized = AntigravityStreamParser.normalizedModelID(model) {
            args += ["--model", normalized]
        }
        let output = try await runCommand(executable: binary, arguments: args, cwd: cwd)
        if let parsed = AntigravityStreamParser.parseOneShotResponse(from: output) {
            return parsed.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func runCommand(executable: String, arguments: [String], cwd: String) async throws -> String {
        let env = await resolvedEnvironment()
        return try await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            process.environment = env
            process.currentDirectoryURL = URL(fileURLWithPath: cwd)
            let stdout = Pipe()
            let stderr = Pipe()
            process.standardOutput = stdout
            process.standardError = stderr
            try process.run()
            let outData = stdout.fileHandleForReading.readDataToEndOfFile()
            let errData = stderr.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let outString = String(data: outData, encoding: .utf8) ?? ""
            if process.terminationStatus != 0 {
                let errString = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                throw AntigravityError.commandFailed(errString.isEmpty ? "agy exited with status \(process.terminationStatus)" : errString)
            }
            return outString
        }.value
    }

    // MARK: - Streaming Execution

    func send(
        streamId: UUID,
        prompt: String,
        cwd: String,
        sessionId: String? = nil,
        model: String? = nil,
        effort: String? = nil,
        permissionMode: PermissionMode = .default,
        isEphemeral: Bool = false
    ) -> AsyncStream<StreamEvent> {
        let stdin = Pipe()
        let stdout = Pipe()
        let stderr = Pipe()
        let log = self.logger
        let sendStartedAt = Date()

        readStderr(stderr, streamId: streamId)

        return AsyncStream<StreamEvent> { continuation in
            let task = Task.detached { [weak self] in
                guard let self else {
                    continuation.finish()
                    return
                }
                do {
                    try await self.spawnProcess(
                        streamId: streamId,
                        prompt: prompt,
                        cwd: cwd,
                        sessionId: sessionId,
                        model: model,
                        effort: effort,
                        permissionMode: permissionMode,
                        isEphemeral: isEphemeral,
                        stdinPipe: stdin,
                        stdoutPipe: stdout,
                        stderrPipe: stderr,
                        onProcessExit: {
                            DispatchQueue.global().asyncAfter(deadline: .now() + 2.0) {
                                continuation.finish()
                            }
                        }
                    )
                } catch {
                    log.error("[Antigravity] spawn failed: \(error.localizedDescription, privacy: .public)")
                    continuation.yield(.user(UserMessage(
                        toolUseId: nil,
                        content: error.localizedDescription,
                        isError: true
                    )))
                    continuation.yield(.result(ResultEvent(
                        durationMs: nil,
                        totalCostUsd: nil,
                        sessionId: sessionId ?? "",
                        isError: true,
                        totalTurns: nil,
                        usage: nil,
                        contextWindow: nil
                    )))
                    continuation.finish()
                    return
                }

                var parser = AntigravityStreamParser()
                var rawLineCount = 0
                for await line in stdout.fileHandleForReading.lineStream() {
                    guard !line.isEmpty else { continue }
                    rawLineCount += 1
                    if rawLineCount == 1 {
                        let elapsed = Date().timeIntervalSince(sendStartedAt)
                        log.info("[Antigravity] first stdout line stream=\(streamId) after=\(String(format: "%.2f", elapsed), privacy: .public)s")
                    }
                    let events = parser.parse(line: line)
                    for event in events {
                        continuation.yield(event)
                    }
                }
                log.info("[Antigravity] stdout ended lines=\(rawLineCount) stream=\(streamId)")
                continuation.finish()
            }

            continuation.onTermination = { reason in
                log.info("[Antigravity] stream terminated reason=\(String(describing: reason), privacy: .public)")
                task.cancel()
                stdout.fileHandleForReading.readabilityHandler = nil
                stdout.fileHandleForReading.closeFile()
            }
        }
    }

    private func spawnProcess(
        streamId: UUID,
        prompt: String,
        cwd: String,
        sessionId: String?,
        model: String?,
        effort: String?,
        permissionMode: PermissionMode,
        isEphemeral: Bool,
        stdinPipe: Pipe,
        stdoutPipe: Pipe,
        stderrPipe: Pipe,
        onProcessExit: (@Sendable () -> Void)?
    ) async throws {
        guard let binary = await findBinary() else {
            throw AntigravityError.binaryNotFound
        }
        let arguments = Self.buildArguments(
            sessionId: sessionId,
            model: model,
            effort: effort,
            permissionMode: permissionMode,
            isEphemeral: isEphemeral
        )
        let environment = await resolvedEnvironment()

        let pid: pid_t
        do {
            pid = try ClaudeCodeServer.spawnInNewProcessGroup(
                executable: binary,
                arguments: arguments,
                environment: environment,
                cwd: cwd,
                stdinReadFD: stdinPipe.fileHandleForReading.fileDescriptor,
                stdoutWriteFD: stdoutPipe.fileHandleForWriting.fileDescriptor,
                stderrWriteFD: stderrPipe.fileHandleForWriting.fileDescriptor
            )
        } catch {
            throw AntigravityError.spawnFailed(error.localizedDescription)
        }

        try? stdinPipe.fileHandleForReading.close()
        try? stdoutPipe.fileHandleForWriting.close()
        try? stderrPipe.fileHandleForWriting.close()

        let stdinHandle = stdinPipe.fileHandleForWriting
        streamPGIDs[streamId] = pid
        stdinHandles[streamId] = stdinHandle
        startDescendantTracker(streamId: streamId, root: pid)

        try ClaudeCodeServer.writeJSONLine(Self.userInputPayload(prompt: prompt), to: stdinHandle)
        logger.info("[Antigravity] launched pid=\(pid) stream=\(streamId) model=\(model ?? "<default>", privacy: .public) session=\(sessionId ?? "<new>", privacy: .public)")

        let log = logger
        Task.detached { [weak self] in
            var status: Int32 = 0
            var rc: pid_t = 0
            repeat {
                rc = waitpid(pid, &status, 0)
            } while rc < 0 && errno == EINTR
            log.info("[Antigravity] process exited pid=\(pid) raw_status=\(status) stream=\(streamId)")
            await self?.handleProcessExit(streamId: streamId)
            onProcessExit?()
        }
    }

    // MARK: - Stdin Steering & Lifecycle

    /// Write an additional NDJSON `user` frame to `agy`'s open stdin so the running
    /// `--input-format stream-json` process handles the follow-up in the same session.
    func steer(streamId: UUID, prompt: String) -> Bool {
        guard let handle = stdinHandles[streamId] else {
            logger.info("[Antigravity] steer declined, stdin already closed stream=\(streamId)")
            return false
        }
        do {
            try ClaudeCodeServer.writeJSONLine(Self.userInputPayload(prompt: prompt), to: handle)
            logger.info("[Antigravity] steered stream=\(streamId) promptLen=\(prompt.count)")
            return true
        } catch {
            logger.warning("[Antigravity] steer failed stream=\(streamId): \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    func closeStdin(streamId: UUID) {
        guard let handle = stdinHandles.removeValue(forKey: streamId) else { return }
        do {
            try handle.close()
            logger.info("[Antigravity] closed stdin stream=\(streamId)")
        } catch {
            logger.warning("[Antigravity] closeStdin error stream=\(streamId): \(error.localizedDescription, privacy: .public)")
        }
    }

    func cancel(streamId: UUID) {
        closeStdin(streamId: streamId)
        guard let pgid = streamPGIDs[streamId] else { return }
        let sid = getsid(pgid)
        let escapees = allKnownDescendants(streamId: streamId, root: pgid, sid: sid)
        logger.info("[Antigravity] sending SIGINT pgid=\(pgid) stream=\(streamId)")
        killpg(pgid, SIGINT)
        for pid in escapees { kill(pid, SIGINT) }

        Task.detached { [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            let finalEscapees = await self?.allKnownDescendants(streamId: streamId, root: pgid, sid: sid) ?? []
            killpg(pgid, SIGKILL)
            for pid in finalEscapees { kill(pid, SIGKILL) }
        }
    }

    func finalize(streamId: UUID) {
        closeStdin(streamId: streamId)
        guard let pgid = streamPGIDs[streamId] else { return }
        let sid = getsid(pgid)
        Task.detached { [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard let self else { return }
            let stillAlive = await self.streamPGIDs[streamId] == pgid
            let escapees = await self.allKnownDescendants(streamId: streamId, root: pgid, sid: sid)
            if stillAlive { killpg(pgid, SIGTERM) }
            for pid in escapees { kill(pid, SIGTERM) }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            if await self.streamPGIDs[streamId] == pgid { killpg(pgid, SIGKILL) }
            for pid in escapees where kill(pid, 0) == 0 { kill(pid, SIGKILL) }
        }
    }

    func cleanup() {
        for (_, task) in descendantTrackers { task.cancel() }
        descendantTrackers.removeAll()

        let snapshots: [(UUID, pid_t, pid_t)] = streamPGIDs.map { ($0.key, $0.value, getsid($0.value)) }
        var allEscapees: [pid_t] = []
        for (streamId, pgid, sid) in snapshots {
            allEscapees.append(contentsOf: allKnownDescendants(streamId: streamId, root: pgid, sid: sid))
        }
        for (_, pgid, _) in snapshots { killpg(pgid, SIGTERM) }
        for pid in allEscapees { kill(pid, SIGTERM) }
        usleep(200_000)
        for (_, pgid, _) in snapshots { killpg(pgid, SIGKILL) }
        for pid in allEscapees { kill(pid, SIGKILL) }

        trackedDescendants.removeAll()
        streamPGIDs.removeAll()
        for (_, handle) in stdinHandles { try? handle.close() }
        stdinHandles.removeAll()
    }

    // MARK: - Descendants & Stderr

    private func startDescendantTracker(streamId: UUID, root: pid_t) {
        let sid = getsid(root)
        let task = Task.detached { [weak self] in
            while !Task.isCancelled {
                let pids = ClaudeCodeServer.descendantPids(of: root, sid: sid)
                if !pids.isEmpty {
                    await self?.mergeTrackedDescendants(streamId: streamId, pids: pids)
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
        descendantTrackers[streamId] = task
    }

    private func mergeTrackedDescendants(streamId: UUID, pids: [pid_t]) {
        trackedDescendants[streamId, default: []].formUnion(pids)
    }

    private func allKnownDescendants(streamId: UUID, root: pid_t, sid: pid_t) -> [pid_t] {
        var union = trackedDescendants[streamId] ?? []
        union.formUnion(ClaudeCodeServer.descendantPids(of: root, sid: sid))
        return union.filter { kill($0, 0) == 0 }
    }

    private func handleProcessExit(streamId: UUID) {
        streamPGIDs.removeValue(forKey: streamId)
        descendantTrackers.removeValue(forKey: streamId)?.cancel()
        closeStdin(streamId: streamId)
        Task.detached { [weak self] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            await self?.clearTrackedDescendants(streamId: streamId)
        }
    }

    private func clearTrackedDescendants(streamId: UUID) {
        trackedDescendants.removeValue(forKey: streamId)
    }

    private func readStderr(_ pipe: Pipe, streamId: UUID) {
        Task.detached { [weak self] in
            for await line in pipe.fileHandleForReading.lineStream() {
                guard !line.isEmpty else { continue }
                await self?.appendStderr(line, for: streamId)
            }
        }
    }

    private func appendStderr(_ line: String, for streamId: UUID) {
        let current = stderrBuffers[streamId] ?? ""
        if current.count < 16_384 {
            stderrBuffers[streamId] = current.isEmpty ? line : "\(current)\n\(line)"
        }
    }

    func consumeStderr(for streamId: UUID) -> String? {
        guard let buffer = stderrBuffers.removeValue(forKey: streamId), !buffer.isEmpty else {
            return nil
        }
        return buffer
    }
}

// MARK: - AgentBackend Conformance

extension AntigravityService: AgentBackend {
    nonisolated var provider: AgentProvider { .antigravity }
    nonisolated var staticCapabilities: CapabilitySet { AgentProvider.antigravity.staticCapabilities }

    /// `--input-format stream-json` keeps stdin open for follow-up user frames.
    nonisolated var supportsSteering: Bool { true }

    func availableReasoningLevels() async -> [ReasoningLevel] {
        Self.defaultReasoningLevels
    }

    func send(_ request: BackendSendRequest) -> AsyncStream<StreamEvent> {
        send(
            streamId: request.streamId,
            prompt: request.prompt,
            cwd: request.cwd,
            sessionId: request.sessionId,
            model: request.model,
            effort: request.effort,
            permissionMode: request.permissionMode,
            isEphemeral: request.isEphemeral
        )
    }
}
