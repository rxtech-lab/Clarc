import Foundation
import RxCodeCore
import os

// MARK: - Process Spawn & Streaming

extension ClaudeCodeServer {

    nonisolated static func settingsForTurn(fastMode: Bool, hookSettingsPath: String?) throws -> URL {
        var settings: [String: JSONValue] = [:]
        if let hookSettingsPath {
            let data = try Data(contentsOf: URL(fileURLWithPath: hookSettingsPath))
            settings = try JSONDecoder().decode([String: JSONValue].self, from: data)
        }
        settings["fastMode"] = .bool(fastMode)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rxcode-turn-\(UUID()).json")
        try JSONEncoder().encode(settings).write(to: url, options: .atomic)
        return url
    }

    // MARK: - Send (spawn + stream)

    /// Spawn the CLI and return a stream of parsed events.
    ///
    /// Architecture: a single `Task.detached` reads stdout line-by-line,
    /// decodes NDJSON, and yields `StreamEvent`s. No intermediate streams,
    /// no shared-actor scheduling issues.
    ///
    /// Multiple concurrent streams are managed independently via `streamId`.
    func send(
        streamId: UUID,
        prompt: String,
        images: [BackendSendRequest.Image] = [],
        cwd: String,
        sessionId: String? = nil,
        model: String? = nil,
        effort: String? = nil,
        fastMode: Bool? = nil,
        hookSettingsPath: String? = nil,
        mcpConfigPath: String? = nil,
        extraSystemPrompt: String? = nil,
        permissionMode: PermissionMode = .default,
        isEphemeral: Bool = false,
        toolPolicy: BackendToolPolicy = .unrestricted,
        hasFallbackModel: Bool = false
    ) -> AsyncStream<StreamEvent> {
        let stdin = Pipe()
        let stdout = Pipe()
        let stderr = Pipe()

        let log = self.logger
        let currentStreamId = streamId
        let sendStartedAt = Date()

        readStderr(stderr, streamId: currentStreamId)

        return AsyncStream<StreamEvent> { continuation in
            let task = Task.detached { [weak self] in
                guard let self else {
                    continuation.finish()
                    return
                }

                // Keep the hook URL in a private file, never in command-line arguments.
                var turnSettings: URL?
                defer { if let turnSettings { try? FileManager.default.removeItem(at: turnSettings) } }
                do {
                    if let fastMode {
                        turnSettings = try Self.settingsForTurn(fastMode: fastMode, hookSettingsPath: hookSettingsPath)
                    }
                    try await self.spawnProcess(
                        streamId: streamId,
                        prompt: prompt,
                        images: images,
                        cwd: cwd,
                        sessionId: sessionId,
                        model: model,
                        effort: effort,
                        hookSettingsPath: turnSettings?.path ?? hookSettingsPath,
                        mcpConfigPath: mcpConfigPath,
                        extraSystemPrompt: extraSystemPrompt,
                        permissionMode: permissionMode,
                        isEphemeral: isEphemeral,
                        toolPolicy: toolPolicy,
                        stdinPipe: stdin,
                        stdoutPipe: stdout,
                        stderrPipe: stderr,
                        onProcessExit: {
                            // Wait 2 seconds after process exit to flush remaining buffers
                            // before finishing the stream. continuation.finish() is thread-safe and
                            // idempotent, so duplicate calls on normal exit are safe.
                            DispatchQueue.global().asyncAfter(deadline: .now() + 2.0) {
                                continuation.finish()
                            }
                        }
                    )
                } catch {
                    // Distinguish "could not launch the CLI" (binary missing,
                    // posix_spawn failed) from "launched but stdin write to
                    // send the user prompt failed" (CLI exited immediately,
                    // broken pipe). Both end the stream, but the latter is a
                    // legitimate runtime hang surfaced through `.result` so
                    // the UI shows a real error bubble instead of a generic
                    // "No response received".
                    log.error("[Stream] spawn failed: \(error.localizedDescription)")
                    let description: String
                    if case ClaudeError.spawnFailed(let msg) = error {
                        description = "Failed to start Claude CLI in \(cwd): \(msg)"
                    } else if case ClaudeError.binaryNotFound = error {
                        description = "Claude CLI binary not found."
                    } else {
                        description = "Failed to send to Claude CLI: \(error.localizedDescription)"
                    }
                    continuation.yield(.user(UserMessage(
                        toolUseId: nil,
                        content: description,
                        isError: true
                    )))
                    continuation.yield(.result(ResultEvent(
                        durationMs: nil, totalCostUsd: nil,
                        sessionId: sessionId ?? "",
                        isError: true, totalTurns: nil, usage: nil, contextWindow: nil
                    )))
                    continuation.finish()
                    return
                }

                // Read stdout line-by-line via `readabilityHandler` rather than
                // `FileHandle.AsyncBytes.lines`: the AsyncBytes iterator wedges
                // when a second concurrent pipe reader is active (cross-project
                // send spawns a second stream while the first is mid-tool-call),
                // so the second CLI's events sit in the pipe and never wake the
                // for-await. Dispatch's readable source delivers reliably.
                var parsedCount = 0
                var failedCount = 0
                let decoder = JSONDecoder()
                log.info("[Stream] starting stdout read loop")

                var rawLineCount = 0
                var capturedSessionId: String?
                for await line in stdout.fileHandleForReading.lineStream() {
                    guard !line.isEmpty else { continue }
                    guard let data = line.data(using: .utf8) else { continue }

                    rawLineCount += 1
                    if rawLineCount == 1 {
                        let elapsed = Date().timeIntervalSince(sendStartedAt)
                        log.info("[Claude] first stdout line stream=\(streamId) after=\(String(format: "%.2f", elapsed), privacy: .public)s")
                    }
                    // Diagnostic logging of raw NDJSON — full content for first 30 lines, then type field only
                    if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                        let type = (json["type"] as? String) ?? "?"
                        if rawLineCount <= 30 {
                            log.info("[Stream:RAW] #\(rawLineCount) type=\(type) line=\(line.prefix(600))")
                        } else if type == "stream_event" || rawLineCount % 50 == 0 {
                            log.info("[Stream:RAW] #\(rawLineCount) type=\(type)")
                        }
                        if capturedSessionId == nil,
                           let sid = (json["session_id"] as? String) ?? (json["sessionId"] as? String) {
                            capturedSessionId = sid
                            Task { await self.recordSessionId(streamId: streamId, sessionId: sid) }
                        }
                        // Claude can send an API rejection as an assistant frame. Preserve
                        // the error for the retry decision without displaying it as a reply.
                        if hasFallbackModel, type == "assistant", let code = json["error"] as? String,
                           AgentFallback.isUnavailable(code) {
                            continuation.yield(.user(UserMessage(toolUseId: nil, content: code, isError: true)))
                            continue
                        }
                        if hasFallbackModel, type == "result", json["is_error"] as? Bool == true {
                            let errors = (json["errors"] as? [String]) ?? []
                            let detail = (errors + [json["result"] as? String ?? ""]).joined(separator: " ")
                            if AgentFallback.isUnavailable(detail) {
                                continuation.yield(.user(UserMessage(toolUseId: nil, content: detail, isError: true)))
                            }
                        }
                        // The init event reports the mode the CLI really runs in. It
                        // falls back to Manual when auto mode is unavailable.
                        if type == "system", (json["subtype"] as? String) == "init",
                           let sid = json["session_id"] as? String,
                           let mode = json["permissionMode"] as? String {
                            Task { await self.permissionServer?.recordClaudeCLIPermissionMode(sid: sid, mode: mode) }
                        }
                    } else if rawLineCount <= 30 {
                        log.info("[Stream:RAW] #\(rawLineCount) non-JSON line=\(line.prefix(600))")
                    }

                    do {
                        let event = try decoder.decode(StreamEvent.self, from: data)
                        parsedCount += 1
                        continuation.yield(event)
                    } catch {
                        failedCount += 1
                        // Yield raw string so partial events still reach the UI
                        continuation.yield(.unknown(line))
                        if failedCount <= 5 {
                            log.warning("[Stream] parse failed #\(failedCount): \(line.prefix(200))")
                        }
                    }
                }

                log.info("[Stream] stdout ended (parsed=\(parsedCount), failed=\(failedCount))")
                continuation.finish()
            }

            continuation.onTermination = { reason in
                log.info("[Stream] terminated (reason=\(String(describing: reason)))")
                task.cancel()
                // Detach the readability handler first so closing the pipe doesn't
                // race a pending callback dispatch, then close to release the FD.
                stdout.fileHandleForReading.readabilityHandler = nil
                stdout.fileHandleForReading.closeFile()
            }
        }
    }

    // MARK: - Descendant tracker

    /// Start a background poller that periodically snapshots every descendant of `root`
    /// and merges them into `trackedDescendants[streamId]`. The accumulated set is the
    /// safety net for descendants that briefly exist as findable children of `root`
    /// before detaching themselves (via `setsid`/`setpgid`) and being reparented away.
    ///
    /// Cancelled in `removeProcess` when the stream ends.
    func startDescendantTracker(streamId: UUID, root: pid_t) {
        // Capture sid once at startup — getsid() on a live root returns the session id,
        // which equals `root` itself since we spawned with POSIX_SPAWN_SETSID.
        let sid = getsid(root)
        let task = Task.detached { [weak self] in
            while !Task.isCancelled {
                let pids = Self.descendantPids(of: root, sid: sid)
                if !pids.isEmpty {
                    await self?.mergeTrackedDescendants(streamId: streamId, pids: pids)
                }
                // 500ms is a balance: short enough to catch transient ppid links before
                // an intermediate parent dies and reparenting hides the child, while not
                // burning measurable CPU on the libproc process-table snapshot.
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
        descendantTrackers[streamId] = task
    }

    func mergeTrackedDescendants(streamId: UUID, pids: [pid_t]) {
        trackedDescendants[streamId, default: []].formUnion(pids)
    }

    /// Union of the live snapshot and every descendant ever seen for this stream.
    /// `kill(pid, 0)` filters out already-reaped pids so signals only target live ones.
    func allKnownDescendants(streamId: UUID, root: pid_t, sid: pid_t) -> [pid_t] {
        var union = trackedDescendants[streamId] ?? []
        union.formUnion(Self.descendantPids(of: root, sid: sid))
        return union.filter { kill($0, 0) == 0 }
    }

    // MARK: - Cancel / Finalize

    /// User-initiated stop. Send SIGINT to the entire process group so subagent
    /// children die alongside the parent. Escalate to SIGKILL after 5 seconds.
    func cancel(streamId: UUID) {
        guard let pgid = streamPGIDs[streamId] else { return }
        // Capture sid while the root is still alive — getsid(pid) returns -1 once
        // the process is fully reaped, but the value is needed for the SIGKILL re-snapshot.
        let sid = getsid(pgid)
        let escapees = allKnownDescendants(streamId: streamId, root: pgid, sid: sid)

        logger.info("Sending SIGINT to claude pgid \(pgid) escapees=\(escapees) (stream=\(streamId))")
        killpg(pgid, SIGINT)
        for pid in escapees { kill(pid, SIGINT) }

        let log = logger
        Task.detached { [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            // Re-snapshot before SIGKILL — picks up anything that emerged in the 5s window.
            let finalEscapees = await self?.allKnownDescendants(streamId: streamId, root: pgid, sid: sid) ?? []
            // killpg/kill on a fully-dead target returns ESRCH — harmless. Send unconditionally
            // to cover any subagent that ignored SIGINT or escaped the process group.
            killpg(pgid, SIGKILL)
            for pid in finalEscapees { kill(pid, SIGKILL) }
            log.debug("Cancel SIGKILL pgid=\(pgid) escapees=\(finalEscapees)")
        }
    }

    /// Thread-finished sweep. Called after the `result` event (and from the exit
    /// handler) to guarantee no subagent process outlives the parent CLI.
    ///
    /// MCP servers and Node children spawned `detached: true` may escape the
    /// parent's process group (via `setsid`/`setpgid`), so `killpg` alone is not
    /// enough. Snapshot the descendant tree before signaling and SIGKILL each
    /// escapee individually as the safety net — running in a detached Task so
    /// actor contention can't delay the escalation.
    func finalize(streamId: UUID) {
        // Claim the entry atomically so a second concurrent caller (e.g. AppState's
        // result-driven finalize racing with the waitpid-driven handleProcessExit)
        // becomes a no-op instead of re-signaling an already-reaped pgid.
        guard let pgid = streamPGIDs.removeValue(forKey: streamId) else { return }
        // Capture sid while the root is still alive — see cancel() for rationale.
        let sid = getsid(pgid)
        let escapees = allKnownDescendants(streamId: streamId, root: pgid, sid: sid)

        logger.info("Finalizing stream — pgid=\(pgid) sid=\(sid) escapees=\(escapees) stream=\(streamId)")
        killpg(pgid, SIGTERM)
        for pid in escapees { kill(pid, SIGTERM) }

        let log = logger
        Task.detached { [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            // Re-snapshot before SIGKILL. By this time the root may have already
            // exited; the accumulated `trackedDescendants` set is what catches
            // session-escaped, reparented processes that no live ps query can find.
            let finalEscapees = await self?.allKnownDescendants(streamId: streamId, root: pgid, sid: sid) ?? []
            killpg(pgid, SIGKILL)
            for pid in finalEscapees { kill(pid, SIGKILL) }
            log.debug("Finalize SIGKILL pgid=\(pgid) escapees=\(finalEscapees)")
        }
    }

    /// Find every descendant pid of `root` (not including `root`). Combines two
    /// strategies for maximum coverage:
    ///
    /// 1. **Parent walk** — BFS over libproc ppid links. Catches everything reachable
    ///    through ppid links from `root`. Works for live, non-reparented trees but
    ///    breaks once an intermediate parent dies and its children are reparented
    ///    to launchd (ppid=1).
    /// 2. **Session match** — for each running pid, compare `getsid(pid)` to the
    ///    passed-in `sid`. Catches descendants that broke out of the pgid (called
    ///    `setpgid`) and whose ppid chain was severed by reparenting, as long as
    ///    they did not call `setsid` themselves. Relies on the root having been
    ///    spawned with `POSIX_SPAWN_SETSID` so that `sid == root`.
    ///
    /// Pass `sid: 0` to skip the session match (e.g., if `getsid(root)` already
    /// returned an error). Callers should capture `sid` while the root is alive,
    /// since `getsid()` on a reaped pid returns -1.
    static func descendantPids(of root: pid_t, sid: pid_t) -> [pid_t] {
        // Read the process table in-process. Spawning `ps` and waiting for it
        // before draining its pipe deadlocked once the table exceeded the 64 KB
        // pipe buffer (~5k processes), parking a concurrency thread per stream.
        let childrenByParent = ProcessTreeProbe.buildProcessChildrenMap()
        let allPids = childrenByParent.values.flatMap { $0 }

        var result = Set<pid_t>()

        // (1) BFS via ppid links — works while parent chain is intact.
        var queue: [pid_t] = [root]
        while !queue.isEmpty {
            let next = queue.removeFirst()
            guard let children = childrenByParent[next] else { continue }
            for child in children where child != root {
                if result.insert(child).inserted {
                    queue.append(child)
                }
            }
        }

        // (2) Session-id match — survives reparenting; misses processes that
        //     called setsid themselves (rare for CLI subagents).
        if sid > 0 {
            for pid in allPids where pid != root {
                if getsid(pid) == sid {
                    result.insert(pid)
                }
            }
        }

        return Array(result)
    }

    // MARK: - Spawn

    /// Launch the streaming `claude` CLI in its own process group via `posix_spawn`.
    ///
    /// Foundation's `Process` does not expose `posix_spawnattr_t`, so the streaming
    /// invocation goes through the raw POSIX API. The new group means the leader's
    /// pid is also its pgid — `killpg(pid, ...)` reaches every subagent the CLI
    /// spawns via the Task tool.
    func spawnProcess(
        streamId: UUID,
        prompt: String,
        images: [BackendSendRequest.Image] = [],
        cwd: String,
        sessionId: String?,
        model: String?,
        effort: String? = nil,
        hookSettingsPath: String?,
        mcpConfigPath: String?,
        extraSystemPrompt: String? = nil,
        permissionMode: PermissionMode = .default,
        isEphemeral: Bool = false,
        toolPolicy: BackendToolPolicy = .unrestricted,
        stdinPipe: Pipe,
        stdoutPipe: Pipe,
        stderrPipe: Pipe,
        onProcessExit: (@Sendable () -> Void)? = nil
    ) async throws {
        let launchStartedAt = Date()
        logger.info("[Claude] launch start stream=\(streamId) cwd=\(cwd, privacy: .public) session=\(sessionId ?? "<new>", privacy: .public) model=\(model ?? "<default>", privacy: .public) mode=\(String(describing: permissionMode), privacy: .public)")

        guard let binary = await findClaudeBinary() else {
            throw ClaudeError.binaryNotFound
        }

        let arguments = buildArguments(
            sessionId: sessionId,
            model: model,
            effort: effort,
            hookSettingsPath: hookSettingsPath,
            mcpConfigPath: mcpConfigPath,
            extraSystemPrompt: extraSystemPrompt,
            permissionMode: permissionMode,
            isEphemeral: isEphemeral,
            toolPolicy: toolPolicy
        )
        let environment = await resolvedEnvironment()

        let stdinReadFD = stdinPipe.fileHandleForReading.fileDescriptor
        let stdoutWriteFD = stdoutPipe.fileHandleForWriting.fileDescriptor
        let stderrWriteFD = stderrPipe.fileHandleForWriting.fileDescriptor

        let pid: pid_t
        do {
            pid = try Self.spawnInNewProcessGroup(
                executable: binary,
                arguments: arguments,
                environment: environment,
                cwd: cwd,
                stdinReadFD: stdinReadFD,
                stdoutWriteFD: stdoutWriteFD,
                stderrWriteFD: stderrWriteFD
            )
        } catch {
            logger.error("Failed to spawn claude: \(error, privacy: .public)")
            throw ClaudeError.spawnFailed(error.localizedDescription)
        }
        let spawnElapsed = Date().timeIntervalSince(launchStartedAt)
        logger.info("[Claude] process launched pid=\(pid) stream=\(streamId) after=\(String(format: "%.2f", spawnElapsed), privacy: .public)s binary=\(binary, privacy: .public)")

        // Parent must release the child-owned pipe ends so EOF propagates correctly.
        try? stdinPipe.fileHandleForReading.close()
        try? stdoutPipe.fileHandleForWriting.close()
        try? stderrPipe.fileHandleForWriting.close()

        do {
            try AgentProcessLifetime.watch(child: pid)
        } catch {
            killpg(pid, SIGKILL)
            while waitpid(pid, nil, 0) < 0 && errno == EINTR {}
            throw ClaudeError.spawnFailed(error.localizedDescription)
        }

        // Keep stdin open for stream-json input protocol. closed in `closeStdin(streamId:)`
        // after the `result` event so the CLI can flush remaining output and exit.
        let stdinHandle = stdinPipe.fileHandleForWriting
        self.streamPGIDs[streamId] = pid
        self.stdinHandles[streamId] = stdinHandle
        self.startDescendantTracker(streamId: streamId, root: pid)

        // Send the initial user prompt as an NDJSON user message.
        let userMessage: [String: Any] = [
            "type": "user",
            "message": [
                "role": "user",
                "content": images.map(\.claudeInput) + [["type": "text", "text": prompt]]
            ]
        ]
        try Self.writeJSONLine(userMessage, to: stdinHandle)
        let promptElapsed = Date().timeIntervalSince(launchStartedAt)
        logger.info("[Claude] initial prompt written stream=\(streamId) after=\(String(format: "%.2f", promptElapsed), privacy: .public)s promptLen=\(prompt.count)")

        logger.info(
            "Spawned claude process pid=\(pid) pgid=\(pid) cwd=\(cwd, privacy: .public) stream=\(streamId)"
        )

        // Wait for the parent CLI to exit on a background thread, then sweep
        // the process group to reap any subagent children that outlived it.
        let log = logger
        let cwdCopy = cwd
        Task.detached { [weak self] in
            var status: Int32 = 0
            var rc: pid_t = 0
            repeat {
                rc = waitpid(pid, &status, 0)
            } while rc < 0 && errno == EINTR

            log.info(
                "claude process exited — pid=\(pid) raw_status=\(status) stream=\(streamId)"
            )

            await self?.handleProcessExit(streamId: streamId, cwd: cwdCopy)
            onProcessExit?()
        }
    }

    /// Run after the parent CLI's `waitpid` returns. Sweep any surviving subagents
    /// in the same process group, then drop bookkeeping for the stream.
    func handleProcessExit(streamId: UUID, cwd: String) async {
        finalize(streamId: streamId)
        removeProcess(streamId: streamId)
        if let sid = consumeSessionId(streamId: streamId) {
            await cliStore.exposeToPicker(sid: sid, cwd: cwd)
        }
    }

    /// Spawn `executable` with `arguments` in its own process group.
    /// Returns the child pid (== pgid since `POSIX_SPAWN_SETPGROUP` with group 0
    /// makes the child its own group leader).
    static func spawnInNewProcessGroup(
        executable: String,
        arguments: [String],
        environment: [String: String],
        cwd: String,
        stdinReadFD: Int32,
        stdoutWriteFD: Int32,
        stderrWriteFD: Int32
    ) throws -> pid_t {
        var fileActions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&fileActions) == 0 else {
            throw ClaudeError.spawnFailed("posix_spawn_file_actions_init failed")
        }
        defer { posix_spawn_file_actions_destroy(&fileActions) }

        _ = posix_spawn_file_actions_adddup2(&fileActions, stdinReadFD, 0)
        _ = posix_spawn_file_actions_adddup2(&fileActions, stdoutWriteFD, 1)
        _ = posix_spawn_file_actions_adddup2(&fileActions, stderrWriteFD, 2)

        let chdirRC = cwd.withCString { cwdPtr in
            posix_spawn_file_actions_addchdir(&fileActions, cwdPtr)
        }
        if chdirRC != 0 {
            throw ClaudeError.spawnFailed("posix_spawn_file_actions_addchdir failed: \(chdirRC)")
        }

        var attr: posix_spawnattr_t?
        guard posix_spawnattr_init(&attr) == 0 else {
            throw ClaudeError.spawnFailed("posix_spawnattr_init failed")
        }
        defer { posix_spawnattr_destroy(&attr) }

        // SETSID makes the child a new session leader (sid == pid == pgid). Session id
        // is preserved across reparenting, so we can locate descendants via getsid()
        // even after an intermediate parent has died and orphans were reparented to
        // launchd. Pure SETPGROUP would not survive reparenting on its own.
        //
        // CLOEXEC_DEFAULT closes every descriptor except the dup2'd stdio in the child.
        // Without it the CLI inherits all of the app's open fds (sockets, files, and the
        // pipes of other concurrent streams), which can exhaust the child's fd table so
        // it dies at startup with "possibly due to low max file descriptors", and keeps
        // other streams' pipe write ends open so their EOF never arrives.
        _ = posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))

        var argv: [UnsafeMutablePointer<CChar>?] = ([executable] + arguments).map { strdup($0) }
        argv.append(nil)
        defer { for p in argv { if let p = p { free(p) } } }

        let envEntries = environment.map { "\($0.key)=\($0.value)" }
        var envp: [UnsafeMutablePointer<CChar>?] = envEntries.map { strdup($0) }
        envp.append(nil)
        defer { for p in envp { if let p = p { free(p) } } }

        var pid: pid_t = 0
        let rc = executable.withCString { execPath in
            posix_spawn(&pid, execPath, &fileActions, &attr, argv, envp)
        }
        if rc != 0 {
            let msg = String(cString: strerror(rc))
            throw ClaudeError.spawnFailed("posix_spawn failed: \(msg) (\(rc))")
        }
        return pid
    }

    // MARK: - Stdin Writer

    /// Serialize a dictionary to JSON and write to stdin as one NDJSON line.
    /// Non-isolated to allow use from `spawnProcess` after `try proc.run()`.
    ///
    /// Uses the Swift-throwing `write(contentsOf:)` rather than the legacy
    /// `write(_:)` — the latter raises an Objective-C `NSFileHandleOperationException`
    /// on broken-pipe (e.g. CLI already died before we sent the user message),
    /// which Swift cannot catch and would terminate the app instead of letting
    /// the caller surface a real error to the user.
    static func writeJSONLine(_ object: [String: Any], to handle: FileHandle) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [])
        try handle.write(contentsOf: data)
        try handle.write(contentsOf: Data([0x0A])) // newline
    }

    /// Deliver extra user input to a turn that is still running.
    ///
    /// This is the same NDJSON `user` frame the initial prompt is written as —
    /// `--input-format stream-json` keeps stdin open for exactly this, and the
    /// CLI folds the message into the turn at its next agent loop boundary. So
    /// steering needs no new transport, only the handle we were already holding
    /// open until `closeStdin(streamId:)`.
    ///
    /// Returns `false` once stdin is gone, which is how a turn that has already
    /// reported its `result` is distinguished from one still running.
    func steer(streamId: UUID, prompt: String) -> Bool {
        guard let handle = stdinHandles[streamId] else {
            logger.info("[Claude] steer declined, stdin already closed stream=\(streamId)")
            return false
        }
        let userMessage: [String: Any] = [
            "type": "user",
            "message": [
                "role": "user",
                "content": [
                    ["type": "text", "text": prompt]
                ]
            ]
        ]
        do {
            try Self.writeJSONLine(userMessage, to: handle)
            logger.info("[Claude] steered stream=\(streamId) promptLen=\(prompt.count)")
            return true
        } catch {
            // A broken pipe here means the CLI exited between the handle lookup
            // and the write. Treat it as "could not steer" so the caller still
            // delivers the message as its own turn.
            logger.warning("[Claude] steer failed stream=\(streamId): \(error.localizedDescription)")
            return false
        }
    }

    /// Close stdin for an active stream. Call this after receiving the `result` event
    /// so the CLI process exits cleanly once it has flushed all remaining output.
    func closeStdin(streamId: UUID) {
        guard let handle = stdinHandles.removeValue(forKey: streamId) else { return }
        do {
            try handle.close()
            logger.info("Closed stdin for stream=\(streamId)")
        } catch {
            logger.warning("closeStdin error for stream=\(streamId): \(error.localizedDescription)")
        }
    }

    /// Remove a stream's bookkeeping from within actor isolation, called from
    /// the waitpid-driven exit handler.
    func removeProcess(streamId: UUID) {
        streamPGIDs.removeValue(forKey: streamId)
        descendantTrackers.removeValue(forKey: streamId)?.cancel()
        // Retain `trackedDescendants[streamId]` long enough for the SIGKILL re-snapshot
        // in cancel/finalize (those run in detached tasks after this method). Clear it
        // after a short delay so the actor doesn't accumulate stale entries.
        let clearKey = streamId
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            await self?.clearTrackedDescendants(streamId: clearKey)
        }
        // If stdin is still open (e.g. abnormal exit before `result`), release the handle.
        if let handle = stdinHandles.removeValue(forKey: streamId) {
            try? handle.close()
        }
    }

    func clearTrackedDescendants(streamId: UUID) {
        trackedDescendants.removeValue(forKey: streamId)
    }

    func recordSessionId(streamId: UUID, sessionId: String) {
        streamSessionIds[streamId] = sessionId
    }

    func consumeSessionId(streamId: UUID) -> String? {
        streamSessionIds.removeValue(forKey: streamId)
    }

    /// Read stderr asynchronously, log each line, and buffer for error reporting.
    nonisolated func readStderr(_ pipe: Pipe, streamId: UUID) {
        let log = logger
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                pipe.fileHandleForReading.readabilityHandler = nil
                return
            }
            if let text = String(data: data, encoding: .utf8) {
                for line in text.split(separator: "\n") {
                    log.debug("[stderr] \(line, privacy: .public)")
                }
                Task { await self?.appendStderr(text, for: streamId) }
            }
        }
    }

    /// Append text to the stderr buffer
    func appendStderr(_ text: String, for streamId: UUID) {
        stderrBuffers[streamId, default: ""] += text
    }

    /// Consume and return the stderr buffer for a given stream
    func consumeStderr(for streamId: UUID) -> String? {
        guard let buffer = stderrBuffers.removeValue(forKey: streamId),
              !buffer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return buffer.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
