import Foundation
import RxCodeCore
import os

// MARK: - Turn Lifecycle & Model Probing

extension ACPService {

    // MARK: - Public Interface

    func send(
        streamId: UUID,
        prompt: String,
        cwd: String,
        sessionId: String?,
        model: String?,
        spec: ACPClientSpec,
        permissionMode: PermissionMode,
        clientSessionKey: String,
        mcpServers: [JSONValue] = [],
        isEphemeral: Bool = false
    ) -> AsyncStream<StreamEvent> {
        logger.info("[ACP] send streamId=\(streamId.uuidString, privacy: .public) client=\(spec.displayName, privacy: .public) launch=\(spec.launch.displayKind, privacy: .public) model=\(model ?? "<default>", privacy: .public) sessionId=\(sessionId ?? "<new>", privacy: .public) mode=\(String(describing: permissionMode), privacy: .public) cwd=\(cwd, privacy: .public) clientKey=\(clientSessionKey, privacy: .public) mcpServers=\(mcpServers.count) promptLen=\(prompt.count)")
        return AsyncStream<StreamEvent> { continuation in
            let task = Task {
                await self.runTurn(
                    streamId: streamId,
                    prompt: prompt,
                    cwd: cwd,
                    incomingSessionId: sessionId,
                    model: model,
                    spec: spec,
                    permissionMode: permissionMode,
                    clientSessionKey: clientSessionKey,
                    mcpServers: mcpServers,
                    isEphemeral: isEphemeral,
                    continuation: continuation
                )
            }
            turnTasks[streamId] = task
            continuation.onTermination = { reason in
                guard case .cancelled = reason else { return }
                Task { await self.cancel(streamId: streamId) }
            }
        }
    }

    /// Runs a standalone text request without adding a chat thread or keeping
    /// the ACP process in the session pool. Used for task board suggestions.
    func generatePlainResponse(
        prompt: String,
        model: String?,
        spec: ACPClientSpec,
        cwd: String
    ) async -> String? {
        let streamId = UUID()
        let timeout = Task {
            try? await Task.sleep(for: .seconds(90))
            if !Task.isCancelled { cancel(streamId: streamId) }
        }
        defer { timeout.cancel() }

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
                    }
                case .result(let result):
                    if result.isError { return nil }
                    completed = true
                default:
                    break
                }
            }
            let trimmed = response.trimmingCharacters(in: .whitespacesAndNewlines)
            return completed && !trimmed.isEmpty ? trimmed : nil
        } onCancel: {
            Task { await self.cancel(streamId: streamId) }
        }
    }

    /// One-shot probe that spawns the agent, runs `initialize` + `session/new`,
    /// reads the model selector (if any), then tears the process down. Used
    /// at install time to populate the model picker without requiring a real
    /// turn.
    ///
    /// Bounded by `timeout` (default 20s) so a hung agent can't wedge the
    /// UI's fetch button.
    func probeModels(
        spec: ACPClientSpec,
        cwd: String,
        timeout: Duration = .seconds(20),
        allowSessionFailure: Bool = false
    ) async throws -> ACPModelConfig? {
        try await withEphemeralAgent(spec: spec, cwd: cwd, label: "probe", timeout: timeout) { key in
            try await self.runProbeSequence(
                key: key, spec: spec, cwd: cwd,
                allowSessionFailure: allowSessionFailure
            )
        }
    }

    /// Spawns a throwaway agent process, runs `body` against it, then tears
    /// the process down. Bounded by `timeout` so a hung agent can't wedge the
    /// caller.
    func withEphemeralAgent<T: Sendable>(
        spec: ACPClientSpec,
        cwd: String,
        label: String,
        timeout: Duration,
        body: @escaping @Sendable (String) async throws -> T
    ) async throws -> T {
        let streamId = UUID()
        let key = "\(label)-\(streamId.uuidString)"
        logger.info("[ACP] \(label, privacy: .public) start: \(spec.displayName, privacy: .public) (launch=\(spec.launch.displayKind, privacy: .public)) cwd=\(cwd, privacy: .public)")

        let (process, stdin, stdout, stderr) = try await spawn(spec: spec, model: nil, cwd: cwd)
        logger.info("[ACP] \(label, privacy: .public) spawned pid=\(process.processIdentifier) for \(spec.displayName, privacy: .public)")

        var entry = SessionEntry(
            process: process,
            stdin: stdin,
            spec: spec,
            cwd: cwd,
            canonicalKey: key,
            isEphemeral: true
        )
        entry.currentStreamId = streamId
        sessions[key] = entry
        streamToKey[streamId] = key

        let generation = entry.generation
        startStderrReader(key: key, generation: generation, stderr: stderr)
        let readerTask = Self.spawnStdoutReader(key: key, generation: generation, stdout: stdout, service: self)
        mutateSession(key) { $0.stdoutReaderTask = readerTask }
        process.terminationHandler = { [weak self] _ in
            Task.detached { await self?.handleProcessExit(key: key, generation: generation) }
        }

        defer {
            readerTask.cancel()
            killSession(key: key)
            streamToKey.removeValue(forKey: streamId)
        }
        do {
            return try await withThrowingTaskGroup(of: T.self) { group in
                group.addTask { try await body(key) }
                group.addTask {
                    try await Task.sleep(for: timeout)
                    throw ACPError.probeTimeout(seconds: Int(timeout.components.seconds))
                }
                guard let value = try await group.next() else { throw ACPError.streamClosed }
                group.cancelAll()
                return value
            }
        } catch {
            let stderrSnapshot = sessions[key]?.stderr.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !stderrSnapshot.isEmpty {
                logger.error("[ACP] \(label, privacy: .public) stderr for \(spec.displayName, privacy: .public): \(stderrSnapshot, privacy: .public)")
            }
            throw error
        }
    }

    func runProbeSequence(
        key: String,
        spec: ACPClientSpec,
        cwd: String,
        allowSessionFailure: Bool = false
    ) async throws -> ACPModelConfig? {
        logger.info("[ACP] probe → initialize \(spec.displayName, privacy: .public)")
        _ = try await sendRequest(
            key: key,
            method: "initialize",
            params: Self.initializeParams(for: spec)
        )
        logger.info("[ACP] probe ← initialize ok \(spec.displayName, privacy: .public)")

        logger.info("[ACP] probe → session/new \(spec.displayName, privacy: .public)")
        let newResult: JSONValue
        do {
            newResult = try await sendRequest(
                key: key,
                method: "session/new",
                params: [
                    "cwd": .string(cwd),
                    "mcpServers": .array([])
                ]
            )
        } catch {
            guard allowSessionFailure else { throw error }
            logger.info("[ACP] package launched but session/new failed for \(spec.displayName, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return nil
        }
        let optionCount = newResult.objectValue?["configOptions"]?.arrayValue?.count ?? 0
        logger.info("[ACP] probe ← session/new ok \(spec.displayName, privacy: .public) configOptions=\(optionCount)")

        let config = Self.parseModelConfig(from: newResult)
        if let config {
            logger.info("[ACP] probe parsed model selector configId=\(config.configId, privacy: .public) current=\(config.currentValue ?? "nil", privacy: .public) models=\(config.options.count) [\(Self.modelListDescription(config.options), privacy: .public)]")
        } else {
            logger.info("[ACP] probe found no model selector for \(spec.displayName, privacy: .public)")
        }
        return config
    }

    // MARK: - Turn Runner

    func runTurn(
        streamId: UUID,
        prompt: String,
        cwd: String,
        incomingSessionId: String?,
        model: String?,
        spec: ACPClientSpec,
        permissionMode: PermissionMode,
        clientSessionKey: String,
        mcpServers: [JSONValue] = [],
        isEphemeral: Bool = false,
        continuation: AsyncStream<StreamEvent>.Continuation
    ) async {
        var resolvedKey = aliasToCanonical[clientSessionKey] ?? clientSessionKey
        var expectedGeneration: UUID?
        defer {
            if startingTurns[resolvedKey] == streamId { startingTurns.removeValue(forKey: resolvedKey) }
            finishTurn(streamId: streamId)
            continuation.finish()
        }
        do {
            // A replacement prompt waits for the previous wire turn to finish.
            // The UI may have already detached its consumer after Stop.
            while let active = sessions[resolvedKey]?.currentStreamId ?? startingTurns[resolvedKey] {
                expectedGeneration = sessions[resolvedKey]?.agentSessionId == nil ? nil : sessions[resolvedKey]?.generation
                guard await waitForTurnEnd(streamId: active) else { throw ACPError.previousTurnUnconfirmed }
                try Task.checkCancellation()
                resolvedKey = aliasToCanonical[clientSessionKey] ?? clientSessionKey
                if let expectedGeneration, sessions[resolvedKey]?.generation != expectedGeneration {
                    throw ACPError.previousTurnUnconfirmed
                }
            }
            try Task.checkCancellation()
            startingTurns[resolvedKey] = streamId
            let canReuse: Bool = {
                guard let existing = sessions[resolvedKey] else { return false }
                guard !existing.isEphemeral else { return false }
                guard existing.spec.id == spec.id else { return false }
                guard existing.cwd == cwd else { return false }
                guard existing.process.isRunning else { return false }
                guard existing.agentSessionId != nil else { return false }
                return true
            }()

            if canReuse {
                try await runReusedTurn(
                    streamId: streamId,
                    poolKey: resolvedKey,
                    prompt: prompt,
                    model: model,
                    permissionMode: permissionMode,
                    continuation: continuation
                )
                return
            }

            // Pool has a stale entry (different spec/cwd or process dead).
            if sessions[resolvedKey] != nil {
                logger.info("[ACP] dropping stale pooled session for key=\(resolvedKey, privacy: .public)")
                killSession(key: resolvedKey)
            }

            try await runFreshTurn(
                streamId: streamId,
                bootstrapKey: clientSessionKey,
                prompt: prompt,
                cwd: cwd,
                incomingSessionId: incomingSessionId,
                model: model,
                spec: spec,
                permissionMode: permissionMode,
                mcpServers: mcpServers,
                isEphemeral: isEphemeral,
                continuation: continuation
            )
        } catch {
            guard !Task.isCancelled else { return }
            if let key = streamToKey[streamId], sessions[key]?.cancellationRequested == true {
                // Older agents can acknowledge cancellation with a JSON-RPC error.
                // The response still closes the prompt and permits the next turn.
                return
            }
            logger.error("[ACP] turn failed: \(error.localizedDescription, privacy: .public)")
            // Resolve the canonical pool key (may still be the bootstrap
            // `pending-…` key if the failure happened before `session/new`
            // returned) and the agent session id for the error result.
            let key = streamToKey[streamId]
            let sessionId = key.flatMap { sessions[$0]?.agentSessionId }
                ?? incomingSessionId ?? ""
            // Put the real failure text into the session's stderr buffer —
            // the `.result(isError:)` UI path renders `consumeStderr` output
            // as the error bubble instead of a generic "returned an error".
            if let key {
                appendStderr(key: key, line: error.localizedDescription)
            }
            // Preserve diagnostics after retiring the failed process. A failed
            // bootstrap must never remain pooled for a retry on the same thread.
            if completedErrors.count >= 100 { completedErrors.removeAll() }
            completedErrors[streamId] = key.flatMap { sessions[$0]?.stderr } ?? error.localizedDescription
            continuation.yield(.user(UserMessage(
                toolUseId: nil,
                content: "ACP error: \(error.localizedDescription)",
                isError: true
            )))
            // Follow the same failure contract as the other backends: an
            // error `.result` so the UI shows a bubble, finalizes streaming,
            // and records the turn as failed. Without it the turn vanishes
            // silently (the `.user` event above carries no toolUseId and is
            // dropped by the stream handler).
            continuation.yield(.result(ResultEvent(
                durationMs: nil,
                totalCostUsd: nil,
                sessionId: sessionId,
                isError: true,
                totalTurns: nil,
                usage: nil,
                contextWindow: nil
            )))
            if let key { killSession(key: key) }
        }
    }

    func runFreshTurn(
        streamId: UUID,
        bootstrapKey: String,
        prompt: String,
        cwd: String,
        incomingSessionId: String?,
        model: String?,
        spec: ACPClientSpec,
        permissionMode: PermissionMode,
        mcpServers: [JSONValue] = [],
        isEphemeral: Bool = false,
        continuation: AsyncStream<StreamEvent>.Continuation
    ) async throws {
        let (process, stdin, stdout, stderr) = try await spawn(spec: spec, model: model, cwd: cwd)
        if Task.isCancelled {
            try? stdin.close()
            if process.isRunning { process.terminate() }
            throw CancellationError()
        }
        var entry = SessionEntry(
            process: process,
            stdin: stdin,
            spec: spec,
            cwd: cwd,
            canonicalKey: bootstrapKey,
            isEphemeral: isEphemeral
        )
        entry.continuation = continuation
        entry.permissionMode = permissionMode
        entry.currentStreamId = streamId
        sessions[bootstrapKey] = entry
        streamToKey[streamId] = bootstrapKey

        // Reader closures capture the canonical key, not the streamId, so
        // the readers keep delivering correctly across turns when the pool
        // entry is later re-keyed to the agent's sessionId.
        let generation = entry.generation
        startStderrReader(key: bootstrapKey, generation: generation, stderr: stderr)
        let readerTask = Self.spawnStdoutReader(key: bootstrapKey, generation: generation, stdout: stdout, service: self)
        mutateSession(bootstrapKey) { $0.stdoutReaderTask = readerTask }
        process.terminationHandler = { [weak self] _ in
            // Use the canonical key at exit time — `handleProcessExit` looks
            // up via the alias map, so this works even if the pool entry has
            // since been re-keyed to the agent's sessionId.
            Task.detached { await self?.handleProcessExit(key: bootstrapKey, generation: generation) }
        }

        let heartbeat = Task.detached { [weak self, displayName = spec.displayName, launchKind = spec.launch.displayKind] in
            let started = Date()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                if Task.isCancelled { break }
                let elapsed = Int(Date().timeIntervalSince(started))
                await self?.heartbeatTick(displayName: displayName, elapsed: elapsed, launchKind: launchKind)
            }
        }

        defer { heartbeat.cancel() }

        // 1. initialize
        let initResult = try await sendRequest(
            key: bootstrapKey,
            method: "initialize",
            params: Self.initializeParams(for: spec)
        )
        heartbeat.cancel()
        logger.info("[ACP] initialize ok for \(spec.displayName, privacy: .public): \(initResult.shortDescription, privacy: .public)")
        if let version = initResult["protocolVersion"]?.intValue, version != 1 {
            throw ACPError.protocolMismatch("expected ACP v1, received v\(version)")
        }
        mutateSession(bootstrapKey) { $0.supportsHostOwnedSteering = Self.supportsHostOwnedSteering(initResult) }
        logger.info("[ACP-MCP] runFreshTurn received \(mcpServers.count, privacy: .public) candidate mcpServers from caller")
        let filteredMCPServers = supportedMCPServers(mcpServers, initResult: initResult)
        mutateSession(bootstrapKey) { entry in
            entry.hasIDEBridge = filteredMCPServers.contains { $0["name"]?.stringValue == "rxcode-ide" }
        }

        continuation.yield(.system(SystemEvent(
            subtype: "init",
            sessionId: incomingSessionId,
            tools: nil,
            model: model,
            claudeCodeVersion: nil
        )))

        // 2. session/new — fresh ACP session backed by the new process. The
        // agent's history will accumulate within this process across pooled
        // turns; we don't use `session/load` because that re-emits the
        // persisted conversation as updates and would duplicate messages.
        let newParams: [String: JSONValue] = [
            "cwd": .string(cwd),
            "mcpServers": .array(filteredMCPServers)
        ]
        let newResult: JSONValue
        do {
            newResult = try await sendRequest(key: bootstrapKey, method: "session/new", params: newParams)
        } catch ACPError.agentError(let code, _) where code == ACPError.authRequiredCode {
            // Replay the method the user signed in with; the agent may keep
            // credentials per process rather than persisting them.
            guard let methodId = spec.authMethodId,
                  ACPAuthMethod.parse(initializeResult: initResult).contains(where: { $0.id == methodId })
            else { throw ACPError.authRequired(clientName: spec.displayName) }
            logger.info("[ACP] session/new requires auth; replaying authenticate methodId=\(methodId, privacy: .public)")
            _ = try await sendRequest(key: bootstrapKey, method: "authenticate", params: ["methodId": .string(methodId)])
            do {
                newResult = try await sendRequest(key: bootstrapKey, method: "session/new", params: newParams)
            } catch ACPError.agentError(let code, _) where code == ACPError.authRequiredCode {
                throw ACPError.authRequired(clientName: spec.displayName)
            }
        }
        guard let agentSessionId = newResult.objectValue?["sessionId"]?.stringValue else {
            throw ACPError.protocolMismatch("session/new returned no sessionId")
        }
        let modelConfig = Self.parseModelConfig(from: newResult)
        let modeSelector = Self.parseModeSelector(from: newResult)
        _ = incomingSessionId

        // Re-key the pool entry to the agent's sessionId so subsequent turns
        // (where AppState's sessionKey is the agent sid) hit the cache.
        let canonicalKey = agentSessionId
        if canonicalKey != bootstrapKey {
            if var moved = sessions.removeValue(forKey: bootstrapKey) {
                moved.canonicalKey = canonicalKey
                moved.agentSessionId = agentSessionId
                moved.modelConfigId = modelConfig?.configId
                moved.modeSelector = modeSelector
                sessions[canonicalKey] = moved
            }
            streamToKey[streamId] = canonicalKey
            aliasToCanonical[bootstrapKey] = canonicalKey
        } else {
            mutateSession(canonicalKey) {
                $0.agentSessionId = agentSessionId
                $0.modelConfigId = modelConfig?.configId
                $0.modeSelector = modeSelector
            }
        }

        if let modelConfig {
            logger.info("[ACP] discovered model selector for \(spec.displayName, privacy: .public) configId=\(modelConfig.configId, privacy: .public) current=\(modelConfig.currentValue ?? "nil", privacy: .public) models=\(modelConfig.options.count) [\(Self.modelListDescription(modelConfig.options), privacy: .public)]")
            continuation.yield(.acpModelsDiscovered(ACPModelsDiscoveredEvent(
                clientId: spec.id,
                config: modelConfig
            )))
        } else {
            logger.info("[ACP] no model selector discovered for \(spec.displayName, privacy: .public)")
        }

        try await applyModelSelection(
            key: canonicalKey,
            agentSessionId: agentSessionId,
            modelConfig: modelConfig,
            model: model
        )
        if !isEphemeral {
            await applyPermissionMode(key: canonicalKey, agentSessionId: agentSessionId, permissionMode: permissionMode)
        }

        continuation.yield(.system(SystemEvent(
            subtype: "session_started",
            sessionId: agentSessionId,
            tools: nil,
            model: model,
            claudeCodeVersion: nil
        )))

        try await runPrompt(
            key: canonicalKey,
            streamId: streamId,
            agentSessionId: agentSessionId,
            prompt: prompt,
            continuation: continuation
        )
    }

    func runReusedTurn(
        streamId: UUID,
        poolKey: String,
        prompt: String,
        model: String?,
        permissionMode: PermissionMode,
        continuation: AsyncStream<StreamEvent>.Continuation
    ) async throws {
        guard let agentSessionId = sessions[poolKey]?.agentSessionId else {
            throw ACPError.protocolMismatch("pooled session missing agentSessionId")
        }
        let modelConfigId = sessions[poolKey]?.modelConfigId
        let spec = sessions[poolKey]!.spec
        logger.info("[ACP] reusing pooled session key=\(poolKey, privacy: .public) agentSid=\(agentSessionId, privacy: .public) client=\(spec.displayName, privacy: .public)")
        logger.info("[ACP-MCP] reused turn — NOT re-sending mcpServers; agent already has whatever was registered at initial session/new")

        // Reset per-turn state and adopt the new streamId/continuation.
        mutateSession(poolKey) { e in
            e.currentStreamId = streamId
            e.continuation = continuation
            e.permissionMode = permissionMode
            e.liveToolCalls.removeAll()
            e.planEmitted = false
            e.planSyntheticId = "acp-plan-\(UUID().uuidString)"
            e.acceptingUpdates = false
            // Clear accumulated stderr so an error bubble for this turn shows
            // only this turn's diagnostics, not prior turns' output.
            e.stderr = ""
        }
        streamToKey[streamId] = poolKey

        continuation.yield(.system(SystemEvent(
            subtype: "init",
            sessionId: agentSessionId,
            tools: nil,
            model: model,
            claudeCodeVersion: nil
        )))

        // Apply model change if the user picked a different one for this turn.
        if let modelConfigId, let model, !model.isEmpty {
            let cfg = ACPModelConfig(configId: modelConfigId, currentValue: nil, options: [
                ACPModelOption(value: model, name: model, description: nil)
            ])
            try await applyModelSelection(
                key: poolKey,
                agentSessionId: agentSessionId,
                modelConfig: cfg,
                model: model
            )
        }
        await applyPermissionMode(key: poolKey, agentSessionId: agentSessionId, permissionMode: permissionMode)

        continuation.yield(.system(SystemEvent(
            subtype: "session_started",
            sessionId: agentSessionId,
            tools: nil,
            model: model,
            claudeCodeVersion: nil
        )))

        try await runPrompt(
            key: poolKey,
            streamId: streamId,
            agentSessionId: agentSessionId,
            prompt: prompt,
            continuation: continuation
        )
    }

    /// Issues `session/set_config_option` to switch the agent's active model
    /// when the user picked a different value than the one currently selected.
    /// Best-effort: failures are logged but don't abort the turn.
    func applyModelSelection(
        key: String,
        agentSessionId: String,
        modelConfig: ACPModelConfig?,
        model: String?
    ) async throws {
        guard let modelConfig,
              let model,
              !model.isEmpty,
              modelConfig.options.contains(where: { $0.value == model }),
              modelConfig.currentValue != model
        else { return }
        do {
            _ = try await sendRequest(
                key: key,
                method: "session/set_config_option",
                params: [
                    "sessionId": .string(agentSessionId),
                    "configId": .string(modelConfig.configId),
                    "value": .string(model)
                ]
            )
        } catch {
            logger.warning("[ACP] session/set_config_option failed for model \(model, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    func runPrompt(
        key: String,
        streamId: UUID,
        agentSessionId: String,
        prompt: String,
        continuation: AsyncStream<StreamEvent>.Continuation
    ) async throws {
        // Flip the gate AFTER any optional `session/set_config_option`
        // exchange so we don't accept stray updates before the prompt is
        // actually in flight.
        try Task.checkCancellation()
        guard sessions[key]?.currentStreamId == streamId else { throw ACPError.streamClosed }
        let requestId = nextRequestId(key: key)
        mutateSession(key) {
            $0.promptRequestId = requestId
            $0.acceptingUpdates = true
        }
        continuation.yield(.acpSteeringAvailable(sessions[key]?.supportsHostOwnedSteering == true))
        let promptResult: JSONValue
        do {
            promptResult = try await sendRequest(
                key: key, method: "session/prompt",
                params: ["sessionId": .string(agentSessionId), "prompt": Self.textPrompt(prompt)],
                requestId: requestId
            )
        } catch {
            await waitForSteeringResponse(key: key)
            throw error
        }
        await waitForSteeringResponse(key: key)

        let stopReason = promptResult.objectValue?["stopReason"]?.stringValue ?? "end_turn"
        continuation.yield(.result(ResultEvent(
            durationMs: nil,
            totalCostUsd: nil,
            sessionId: agentSessionId,
            isError: stopReason == "refusal",
            totalTurns: nil,
            usage: nil,
            contextWindow: nil
        )))
    }

    func heartbeatTick(displayName: String, elapsed: Int, launchKind: String) {
        let hint = launchKind == "npx"
            ? " (npx cold-start is ~10s; first run may install the package)"
            : ""
        logger.notice("[ACP] still waiting for \(displayName, privacy: .public) response after \(elapsed)s\(hint, privacy: .public)")
    }
}
