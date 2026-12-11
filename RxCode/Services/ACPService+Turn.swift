import Foundation
import RxCodeCore
import os

// MARK: - Turn Lifecycle

extension ACPService {

    // MARK: - Public Interface

    func send(
        streamId: UUID,
        prompt: String,
        cwd: String,
        sessionId: String?,
        model: String?,
        effort: String? = nil,
        spec: ACPClientSpec,
        permissionMode: PermissionMode,
        clientSessionKey: String,
        mcpServers: [JSONValue] = [],
        isEphemeral: Bool = false,
        useThreadModelForAutoReview: Bool = false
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
                    effort: effort,
                    spec: spec,
                    permissionMode: permissionMode,
                    clientSessionKey: clientSessionKey,
                    mcpServers: mcpServers,
                    isEphemeral: isEphemeral,
                    useThreadModelForAutoReview: useThreadModelForAutoReview,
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

    // MARK: - Turn Runner

    func runTurn(
        streamId: UUID,
        prompt: String,
        cwd: String,
        incomingSessionId: String?,
        model: String?,
        effort: String? = nil,
        spec: ACPClientSpec,
        permissionMode: PermissionMode,
        clientSessionKey: String,
        mcpServers: [JSONValue] = [],
        isEphemeral: Bool = false,
        useThreadModelForAutoReview: Bool = false,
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
            let reloadSessionID = sessions[resolvedKey].flatMap { entry in
                entry.supportsMCPReload && entry.managedMCPRevision != managedMCPRevision
                    && entry.spec.id == spec.id && entry.cwd == cwd ? entry.agentSessionId : nil
            }
            let canReuse: Bool = {
                guard reloadSessionID == nil else { return false }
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
                    effort: effort,
                    permissionMode: permissionMode,
                    useThreadModelForAutoReview: useThreadModelForAutoReview,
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
                reloadSessionID: reloadSessionID,
                model: model,
                effort: effort,
                spec: spec,
                permissionMode: permissionMode,
                mcpServers: mcpServers,
                isEphemeral: isEphemeral,
                useThreadModelForAutoReview: useThreadModelForAutoReview,
                continuation: continuation
            )
        } catch let restoreError as ACPError where {
            if case .sessionRestoreFailed = restoreError { return true }
            return false
        }() {
            guard !Task.isCancelled else { return }
            let key = streamToKey[streamId]
            if case let .sessionRestoreFailed(failedSessionId, failedClientId, detail) = restoreError {
                logger.warning("[ACP] session restore failed sessionId=\(failedSessionId, privacy: .public) detail=\(detail, privacy: .public)")
                continuation.yield(.acpRestoreFailed(ACPRestoreFailureEvent(
                    sessionId: failedSessionId,
                    clientId: failedClientId,
                    message: detail
                )))
                continuation.yield(.result(ResultEvent(
                    durationMs: nil,
                    totalCostUsd: nil,
                    sessionId: failedSessionId,
                    isError: true,
                    totalTurns: nil,
                    usage: nil,
                    contextWindow: nil
                )))
            }
            if let key { killSession(key: key) }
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
        reloadSessionID: String? = nil,
        model: String?,
        effort: String? = nil,
        spec: ACPClientSpec,
        permissionMode: PermissionMode,
        mcpServers: [JSONValue] = [],
        isEphemeral: Bool = false,
        useThreadModelForAutoReview: Bool,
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
        entry.permissionMode = permissionModeOverrides[streamId] ?? permissionMode
        entry.useThreadModelForAutoReview = useThreadModelForAutoReview
        entry.model = model?.isEmpty == false ? model : nil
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
        mutateSession(bootstrapKey) { $0.steeringMode = Self.steeringMode(for: initResult, spec: spec) }
        logger.info("[ACP-MCP] runFreshTurn received \(mcpServers.count, privacy: .public) candidate mcpServers from caller")
        let filteredMCPServers = supportedMCPServers(mcpServers, initResult: initResult)
        let supportsResume = Self.agentSupportsResumeSession(initResult)
        let supportsLoad = Self.agentSupportsLoadSession(initResult)
        mutateSession(bootstrapKey) { entry in
            entry.hasIDEBridge = filteredMCPServers.contains { $0["name"]?.stringValue == "rxcode-ide" }
            entry.supportsMCPReload = !isEphemeral && entry.hasIDEBridge && supportsLoad
            entry.managedMCPRevision = managedMCPRevision
        }

        continuation.yield(.system(SystemEvent(
            subtype: "init",
            sessionId: incomingSessionId,
            tools: nil,
            model: model,
            claudeCodeVersion: nil
        )))

        // Reload or restore on a fresh process. Keep acceptingUpdates false
        // while `session/load` replays historical messages so they are not
        // rendered as live output.
        var sessionParams: [String: JSONValue] = [
            "cwd": .string(cwd),
            "mcpServers": .array(filteredMCPServers)
        ]
        let newResult: JSONValue
        let agentSessionId: String
        var didRestoreExistingSession = false

        if let reloadSessionID, supportsLoad {
            sessionParams["sessionId"] = .string(reloadSessionID)
            newResult = try await sendRequest(key: bootstrapKey, method: "session/load", params: sessionParams)
            agentSessionId = newResult["sessionId"]?.stringValue ?? reloadSessionID
            didRestoreExistingSession = true
        } else if let incomingSessionId, !incomingSessionId.isEmpty, !isEphemeral,
                  (supportsResume || supportsLoad || Self.isAntigravityClient(spec)) {
            let restored = try await restorePersistedSession(
                key: bootstrapKey,
                sessionId: incomingSessionId,
                spec: spec,
                initialized: initResult,
                baseParams: sessionParams,
                supportsResume: supportsResume,
                supportsLoad: supportsLoad
            )
            newResult = restored.result
            agentSessionId = restored.sessionId
            didRestoreExistingSession = true
        } else {
            newResult = try await createSession(key: bootstrapKey, spec: spec, initialized: initResult, params: sessionParams)
            guard let newID = newResult["sessionId"]?.stringValue else {
                throw ACPError.protocolMismatch("session/new returned no sessionId")
            }
            agentSessionId = newID
        }
        let modelConfig = Self.parseModelConfig(from: newResult)
        let modeSelector = Self.parseModeSelector(from: newResult)
        let hasConfigOptions = newResult["configOptions"]?.arrayValue != nil
        let thinkingSelector = Self.parseThinkingSelector(from: newResult)

        // Re-key the pool entry to the agent's sessionId so subsequent turns
        // (where AppState's sessionKey is the agent sid) hit the cache.
        // Separate subprocesses can return the same native ID. Keep one-shot
        // sessions under their own key so they never replace the thread.
        let canonicalKey = isEphemeral ? bootstrapKey : agentSessionId
        if canonicalKey != bootstrapKey {
            if var moved = sessions.removeValue(forKey: bootstrapKey) {
                moved.canonicalKey = canonicalKey
                moved.agentSessionId = agentSessionId
                moved.modelConfigId = modelConfig?.configId
                moved.modeSelector = modeSelector
                moved.hasConfigOptions = hasConfigOptions
                moved.thinkingSelector = thinkingSelector
                moved.needsModeReapply = didRestoreExistingSession
                sessions[canonicalKey] = moved
            }
            streamToKey[streamId] = canonicalKey
            aliasToCanonical[bootstrapKey] = canonicalKey
        } else {
            mutateSession(canonicalKey) {
                $0.agentSessionId = agentSessionId
                $0.modelConfigId = modelConfig?.configId
                $0.modeSelector = modeSelector
                $0.hasConfigOptions = hasConfigOptions
                $0.thinkingSelector = thinkingSelector
                $0.needsModeReapply = didRestoreExistingSession
            }
        }

        if let modelConfig {
            mutateSession(canonicalKey) { $0.model = modelConfig.currentValue ?? $0.model }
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
            let modeConfirmed = await applyPermissionMode(
                key: canonicalKey,
                streamId: streamId,
                forceReapply: didRestoreExistingSession
            )
            if !modeConfirmed, sessions[canonicalKey]?.permissionMode == .default {
                throw ACPError.manualModeUnconfirmed(clientName: spec.displayName)
            }
        }
        await applyThinking(effort, key: canonicalKey, sessionId: agentSessionId)
        publishThinkingLevels(key: canonicalKey, requestedModel: model)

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
        effort: String?,
        permissionMode: PermissionMode,
        useThreadModelForAutoReview: Bool,
        continuation: AsyncStream<StreamEvent>.Continuation
    ) async throws {
        guard let agentSessionId = sessions[poolKey]?.agentSessionId else {
            throw ACPError.protocolMismatch("pooled session missing agentSessionId")
        }
        let modelConfigId = sessions[poolKey]?.modelConfigId
        let spec = sessions[poolKey]!.spec
        let forceModeReapply = sessions[poolKey]?.needsModeReapply == true
        logger.info("[ACP] reusing pooled session key=\(poolKey, privacy: .public) agentSid=\(agentSessionId, privacy: .public) client=\(spec.displayName, privacy: .public)")

        // Reset per-turn state and adopt the new streamId/continuation.
        mutateSession(poolKey) { e in
            e.currentStreamId = streamId
            e.continuation = continuation
            e.permissionMode = permissionModeOverrides[streamId] ?? permissionMode
            e.useThreadModelForAutoReview = useThreadModelForAutoReview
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
            let cfg = ACPModelConfig(configId: modelConfigId, currentValue: sessions[poolKey]?.model, options: [
                ACPModelOption(value: model, name: model, description: nil)
            ])
            try await applyModelSelection(
                key: poolKey,
                agentSessionId: agentSessionId,
                modelConfig: cfg,
                model: model
            )
        }
        let modeConfirmed = await applyPermissionMode(
            key: poolKey,
            streamId: streamId,
            forceReapply: forceModeReapply
        )
        if !modeConfirmed, sessions[poolKey]?.permissionMode == .default {
            throw ACPError.manualModeUnconfirmed(clientName: spec.displayName)
        }
        await applyThinking(effort, key: poolKey, sessionId: agentSessionId)
        publishThinkingLevels(key: poolKey, requestedModel: model)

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

    /// Restores a persisted ACP session across process restarts.
    /// Prefers `session/resume` (falling back to the requested `sessionId` when
    /// the agent omits it, as catalog Antigravity 1.5.2 does), then falls back
    /// to replay-suppressed `session/load`. Throws `ACPError.sessionRestoreFailed`
    /// instead of silently opening a brand-new session.
    private func restorePersistedSession(
        key: String,
        sessionId: String,
        spec: ACPClientSpec,
        initialized: JSONValue,
        baseParams: [String: JSONValue],
        supportsResume: Bool,
        supportsLoad: Bool
    ) async throws -> (result: JSONValue, sessionId: String) {
        var params = baseParams
        params["sessionId"] = .string(sessionId)

        var lastError: Error?
        if supportsResume {
            do {
                let result = try await sendAuthenticatedSessionRequest(
                    key: key,
                    method: "session/resume",
                    spec: spec,
                    initialized: initialized,
                    params: params
                )
                let resolvedId = result["sessionId"]?.stringValue ?? sessionId
                logger.info("[ACP] session/resume ok sessionId=\(resolvedId, privacy: .public) client=\(spec.displayName, privacy: .public)")
                return (result, resolvedId)
            } catch ACPError.authRequired(let name) {
                throw ACPError.authRequired(clientName: name)
            } catch {
                logger.warning("[ACP] session/resume failed for \(sessionId, privacy: .public): \(error.localizedDescription, privacy: .public)")
                lastError = error
            }
        }

        if supportsLoad {
            do {
                // `acceptingUpdates` stays false throughout `session/load`, so
                // historical transcript replay notifications are discarded.
                let result = try await sendAuthenticatedSessionRequest(
                    key: key,
                    method: "session/load",
                    spec: spec,
                    initialized: initialized,
                    params: params
                )
                let resolvedId = result["sessionId"]?.stringValue ?? sessionId
                logger.info("[ACP] session/load ok sessionId=\(resolvedId, privacy: .public) client=\(spec.displayName, privacy: .public)")
                return (result, resolvedId)
            } catch ACPError.authRequired(let name) {
                throw ACPError.authRequired(clientName: name)
            } catch {
                logger.warning("[ACP] session/load failed for \(sessionId, privacy: .public): \(error.localizedDescription, privacy: .public)")
                lastError = error
            }
        }

        let detail = lastError?.localizedDescription
            ?? "\(spec.displayName) could not restore this saved conversation."
        throw ACPError.sessionRestoreFailed(
            sessionId: sessionId,
            clientId: spec.id,
            detail: detail
        )
    }

    private func sendAuthenticatedSessionRequest(
        key: String,
        method: String,
        spec: ACPClientSpec,
        initialized: JSONValue,
        params: [String: JSONValue]
    ) async throws -> JSONValue {
        do {
            return try await sendRequest(key: key, method: method, params: params)
        } catch ACPError.agentError(let code, _) where code == ACPError.authRequiredCode {
            guard let methodId = spec.authMethodId,
                  ACPAuthMethod.parse(initializeResult: initialized).contains(where: { $0.id == methodId })
            else { throw ACPError.authRequired(clientName: spec.displayName) }
            _ = try await sendRequest(key: key, method: "authenticate", params: ["methodId": .string(methodId)])
            do {
                return try await sendRequest(key: key, method: method, params: params)
            } catch ACPError.agentError(let code, _) where code == ACPError.authRequiredCode {
                throw ACPError.authRequired(clientName: spec.displayName)
            }
        }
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
            let response = try await setConfigOption(key: key, sessionId: agentSessionId, id: modelConfig.configId, value: model)
            recordThinkingConfig(key: key, response: response)
            mutateSession(key) { $0.model = Self.parseModelConfig(from: response)?.currentValue ?? model }
        } catch {
            logger.warning("[ACP] session/set_config_option failed for model \(model, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    func createSession(key: String, spec: ACPClientSpec, initialized: JSONValue, params: [String: JSONValue]) async throws -> JSONValue {
        try await sendAuthenticatedSessionRequest(
            key: key,
            method: "session/new",
            spec: spec,
            initialized: initialized,
            params: params
        )
    }

    func setConfigOption(key: String, sessionId: String, id: String, value: String) async throws -> JSONValue {
        try await sendRequest(key: key, method: "session/set_config_option", params: [
            "sessionId": .string(sessionId), "configId": .string(id), "value": .string(value)
        ])
    }

    func recordThinkingConfig(key: String, response: JSONValue) {
        guard response["configOptions"]?.arrayValue != nil else { return }
        mutateSession(key) {
            $0.hasConfigOptions = true
            $0.thinkingSelector = Self.parseThinkingSelector(from: response)
        }
    }

    func publishThinkingLevels(key: String, requestedModel: String? = nil) {
        guard let entry = sessions[key], !entry.isEphemeral,
              entry.hasConfigOptions || entry.thinkingSelector != nil else { return }
        let model = requestedModel ?? entry.model ?? ""
        entry.continuation?.yield(.acpThinkingLevelsDiscovered(
            clientId: entry.spec.id, model: model, levels: entry.thinkingSelector?.levels ?? []
        ))
    }

    func applyThinking(_ requested: String?, key: String, sessionId: String) async {
        guard let entry = sessions[key], let selector = entry.thinkingSelector else { return }
        let defaultKey = "\(entry.model ?? "")::\(selector.id)"
        let explicit = selector.levels.first { $0.id == requested }?.id
        guard let target = explicit ?? entry.thinkingDefaults[defaultKey],
              selector.levels.contains(where: { $0.id == target }) else { return }

        if selector.currentValue != target {
            do {
                let response = try await setConfigOption(key: key, sessionId: sessionId, id: selector.id, value: target)
                recordThinkingConfig(key: key, response: response)
                if response["configOptions"]?.arrayValue != nil {
                    guard sessions[key]?.thinkingSelector?.currentValue == target else { return }
                } else {
                    mutateSession(key) { $0.thinkingSelector?.currentValue = target }
                }
                if explicit != nil, entry.thinkingDefaults[defaultKey] == nil {
                    mutateSession(key) { $0.thinkingDefaults[defaultKey] = selector.currentValue }
                }
            } catch {
                logger.warning("[ACP] could not change thinking level: \(error.localizedDescription, privacy: .public)")
                return
            }
        }
        if explicit == nil {
            mutateSession(key) { $0.thinkingDefaults.removeValue(forKey: defaultKey) }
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
            $0.activePromptRequestIds = [requestId]
            $0.latestPromptResult = nil
            $0.latestPromptError = nil
            $0.acceptingUpdates = true
        }
        publishSteeringAvailability(key: key)
        let frame: JSONValue = .object([
            "jsonrpc": .string("2.0"),
            "id": .number(Double(requestId)),
            "method": .string("session/prompt"),
            "params": .object(["sessionId": .string(agentSessionId), "prompt": Self.textPrompt(prompt)])
        ])
        do {
            try writeFrame(key: key, frame: frame)
        } catch {
            mutateSession(key) {
                $0.activePromptRequestIds.remove(requestId)
                $0.acceptingUpdates = false
            }
            await waitForSteeringResponse(key: key)
            throw error
        }

        let promptResult: JSONValue
        do {
            promptResult = try await withCheckedThrowingContinuation { completion in
                guard let entry = sessions[key] else {
                    completion.resume(throwing: ACPError.streamClosed)
                    return
                }
                if entry.activePromptRequestIds.isEmpty {
                    if let error = entry.latestPromptError {
                        completion.resume(throwing: error)
                    } else {
                        completion.resume(returning: entry.latestPromptResult ?? .null)
                    }
                } else {
                    mutateSession(key) { $0.promptCompletion = completion }
                }
            }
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
