import Foundation
import RxCodeCore
import os

extension ACPService {
    struct ModelProbeResult: Sendable {
        let model: ACPModelConfig?
        let thinkingLevelsByModel: [String: [ReasoningLevel]]
    }

    /// Max models probed sequentially during a single catalog probe so small
    /// catalogs (such as Google Antigravity) get per-model thinking levels in
    /// one process without stalling large multi-provider catalogs.
    private static let maxCatalogThinkingProbeModels = 12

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
        try await probeModelCatalog(
            spec: spec,
            cwd: cwd,
            timeout: timeout,
            allowSessionFailure: allowSessionFailure
        ).model
    }

    /// Probes both the model catalog and thinking levels in a single ephemeral
    /// ACP session so discovered thinking levels can be stored alongside the
    /// client's models.
    func probeModelCatalog(
        spec: ACPClientSpec,
        cwd: String,
        timeout: Duration = .seconds(20),
        allowSessionFailure: Bool = false
    ) async throws -> ModelProbeResult {
        try await withEphemeralAgent(spec: spec, cwd: cwd, label: "probe", timeout: timeout) { key in
            guard let result = try await self.runProbeSequence(
                key: key, spec: spec, cwd: cwd,
                allowSessionFailure: allowSessionFailure
            ) else {
                return ModelProbeResult(model: nil, thinkingLevelsByModel: [:])
            }

            var thinkingByModel: [String: [ReasoningLevel]] = [:]
            let activeModel = result.model?.currentValue ?? ""
            if result.hasConfigOptions || result.thinking != nil {
                thinkingByModel[activeModel] = result.thinking?.levels ?? []
            }

            if let config = result.model,
               config.options.count <= Self.maxCatalogThinkingProbeModels {
                for option in config.options where option.value != activeModel {
                    guard !Task.isCancelled else { break }
                    if let updated = try? await self.setConfigOption(
                        key: key,
                        sessionId: result.sessionId,
                        id: config.configId,
                        value: option.value
                    ), updated["configOptions"]?.arrayValue != nil {
                        thinkingByModel[option.value] = Self.parseThinkingSelector(from: updated)?.levels ?? []
                    }
                }
            }

            return ModelProbeResult(model: result.model, thinkingLevelsByModel: thinkingByModel)
        }
    }

    func probeThinkingLevels(spec: ACPClientSpec, cwd: String, model: String) async throws -> [ReasoningLevel] {
        try await withEphemeralAgent(spec: spec, cwd: cwd, label: "thinking-probe", timeout: .seconds(15), model: model) { key in
            guard let result = try await self.runProbeSequence(key: key, spec: spec, cwd: cwd) else { return [] }
            let config = result.model
            if let config, !model.isEmpty, model != config.currentValue {
                guard config.options.contains(where: { $0.value == model }) else { return [] }
                let updated = try await self.setConfigOption(key: key, sessionId: result.sessionId, id: config.configId, value: model)
                if updated["configOptions"]?.arrayValue != nil {
                    return Self.parseThinkingSelector(from: updated)?.levels ?? []
                }
            }
            return result.thinking?.levels ?? []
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
        model: String? = nil,
        body: @escaping @Sendable (String) async throws -> T
    ) async throws -> T {
        let streamId = UUID()
        let key = "\(label)-\(streamId.uuidString)"
        logger.info("[ACP] \(label, privacy: .public) start: \(spec.displayName, privacy: .public) (launch=\(spec.launch.displayKind, privacy: .public)) cwd=\(cwd, privacy: .public)")

        let (process, stdin, stdout, stderr) = try await spawn(spec: spec, model: model.flatMap { $0.isEmpty ? nil : $0 }, cwd: cwd)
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
    ) async throws -> (sessionId: String, model: ACPModelConfig?, thinking: ThinkingSelector?, hasConfigOptions: Bool)? {
        logger.info("[ACP] probe → initialize \(spec.displayName, privacy: .public)")
        let initialized = try await sendRequest(
            key: key,
            method: "initialize",
            params: Self.initializeParams(for: spec)
        )
        logger.info("[ACP] probe ← initialize ok \(spec.displayName, privacy: .public)")

        logger.info("[ACP] probe → session/new \(spec.displayName, privacy: .public)")
        let newResult: JSONValue
        do {
            newResult = try await createSession(key: key, spec: spec, initialized: initialized, params: [
                "cwd": .string(cwd), "mcpServers": .array([])
            ])
        } catch {
            guard allowSessionFailure else { throw error }
            logger.info("[ACP] package launched but session/new failed for \(spec.displayName, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return nil
        }
        let hasConfigOptions = newResult.objectValue?["configOptions"]?.arrayValue != nil
        let optionCount = newResult.objectValue?["configOptions"]?.arrayValue?.count ?? 0
        logger.info("[ACP] probe ← session/new ok \(spec.displayName, privacy: .public) configOptions=\(optionCount)")

        let config = Self.parseModelConfig(from: newResult)
        if let config {
            logger.info("[ACP] probe parsed model selector configId=\(config.configId, privacy: .public) current=\(config.currentValue ?? "nil", privacy: .public) models=\(config.options.count) [\(Self.modelListDescription(config.options), privacy: .public)]")
        } else {
            logger.info("[ACP] probe found no model selector for \(spec.displayName, privacy: .public)")
        }
        guard let sessionId = newResult["sessionId"]?.stringValue else {
            throw ACPError.protocolMismatch("session/new returned no sessionId")
        }
        return (sessionId, config, Self.parseThinkingSelector(from: newResult), hasConfigOptions)
    }
}
