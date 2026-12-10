import Foundation
import RxCodeCore
import os

// MARK: - Permission Modes

extension ACPService {

    /// How an ACP agent exposes its session mode, discovered from `session/new`.
    /// Newer agents publish a `SessionConfigOption` with `category: "mode"`;
    /// older ones publish `modes: {currentModeId, availableModes}`.
    struct ModeSelector: Sendable, Equatable {
        enum Transport: Sendable, Equatable {
            /// `session/set_mode` with `modeId`.
            case sessionMode
            /// `session/set_config_option` with this `configId`.
            case configOption(id: String)
        }

        let transport: Transport
        /// The agent's own auto mode, if it has one.
        let autoModeId: String?
        let bypassModeId: String?
        /// The mode restored when RxCode handles approvals itself.
        let baselineModeId: String?
        var currentModeId: String?

        var isAutoActive: Bool {
            autoModeId != nil && currentModeId == autoModeId
        }
    }

    /// True for the mode an agent names "auto" (Claude's classifier mode, codex-acp's
    /// workspace-write preset). Matches the id or the display name.
    nonisolated static func isAutoMode(id: String?, name: String?) -> Bool {
        id?.lowercased() == "auto" || name?.lowercased() == "auto"
    }

    nonisolated static func parseModeSelector(from result: JSONValue) -> ModeSelector? {
        let object = result.objectValue ?? [:]
        if let configOptions = object["configOptions"]?.arrayValue {
            for option in configOptions {
                guard let obj = option.objectValue,
                      obj["category"]?.stringValue == "mode",
                      obj["type"]?.stringValue == "select",
                      let configId = obj["id"]?.stringValue,
                      let values = obj["options"]?.arrayValue
                else { continue }
                let flattened = values.flatMap { entry -> [[String: JSONValue]] in
                    guard let entryObj = entry.objectValue else { return [] }
                    if let group = entryObj["options"]?.arrayValue { return group.compactMap(\.objectValue) }
                    return [entryObj]
                }
                return modeSelector(transport: .configOption(id: configId), modes: flattened,
                                    idKey: "value", current: obj["currentValue"]?.stringValue)
            }
        }
        if let modes = object["modes"]?.objectValue,
           let available = modes["availableModes"]?.arrayValue {
            return modeSelector(transport: .sessionMode, modes: available.compactMap(\.objectValue),
                                idKey: "id", current: modes["currentModeId"]?.stringValue)
        }
        return nil
    }

    private nonisolated static func modeSelector(transport: ModeSelector.Transport, modes: [[String: JSONValue]],
                                                 idKey: String, current: String?) -> ModeSelector {
        let auto = modes.first {
            isAutoMode(id: $0[idKey]?.stringValue, name: $0["name"]?.stringValue)
        }?[idKey]?.stringValue
        func findMode(_ names: Set<String>) -> String? {
            modes.first { mode in
                [mode[idKey]?.stringValue, mode["name"]?.stringValue]
                    .compactMap { $0?.lowercased() }
                    .contains(where: names.contains)
            }?[idKey]?.stringValue
        }
        let bypass = findMode(["bypasspermissions", "bypass", "full-access", "full access", "yolo"])
        let ask = findMode(["default", "ask", "manual", "normal", "confirm"])
        let baseline = ask ?? (current == auto || current == bypass ? findMode(["read-only", "read only"]) : current)
        return ModeSelector(transport: transport, autoModeId: auto, bypassModeId: bypass,
                            baselineModeId: baseline, currentModeId: current)
    }

    nonisolated static func targetModeId(for mode: PermissionMode, selector: ModeSelector,
                                        useThreadModel: Bool = false) -> String? {
        if mode == .auto, !useThreadModel, let auto = selector.autoModeId { return auto }
        if mode == .bypassPermissions, selector.baselineModeId != nil, let bypass = selector.bypassModeId { return bypass }
        return selector.baselineModeId
    }

    func updatePermissionMode(streamId: UUID, mode: PermissionMode) async -> [String] {
        guard turnTasks[streamId] != nil else { return [] }
        permissionModeOverrides[streamId] = mode
        guard let key = streamToKey[streamId], sessions[key]?.currentStreamId == streamId else { return [] }
        mutateSession(key) { $0.permissionMode = mode }
        if sessions[key]?.acceptingUpdates == true {
            Task { await applyPermissionMode(key: key, streamId: streamId) }
        }
        return mode == .bypassPermissions ? bypassPendingPermissions(key: key) : []
    }

    /// Serialize native mode changes and re-read the desired mode after each
    /// reply so a change during startup or an active prompt takes effect.
    func applyPermissionMode(key: String, streamId: UUID) async {
        guard let entry = sessions[key], entry.currentStreamId == streamId,
              !entry.applyingPermissionMode, let agentSessionId = entry.agentSessionId else { return }
        mutateSession(key) { $0.applyingPermissionMode = true }
        defer {
            if sessions[key]?.currentStreamId == streamId {
                mutateSession(key) { $0.applyingPermissionMode = false }
            }
        }
        while let current = sessions[key], current.currentStreamId == streamId, !current.cancellationRequested,
              let selector = current.modeSelector {
            guard let target = Self.targetModeId(for: current.permissionMode, selector: selector,
                                                 useThreadModel: current.useThreadModelForAutoReview),
                  target != selector.currentModeId else { return }
            // If the turn stops before the acknowledgement, the next one sends
            // its desired mode again instead of relying on the cached value.
            mutateSession(key) { $0.modeSelector?.currentModeId = nil }
            let applied = await setNativeMode(key: key, agentSessionId: agentSessionId, selector: selector, target: target)
            guard sessions[key]?.currentStreamId == streamId else { return }
            if applied {
                mutateSession(key) { $0.modeSelector?.currentModeId = target }
            } else if sessions[key]?.permissionMode == current.permissionMode {
                return
            }
        }
    }

    private func setNativeMode(key: String, agentSessionId: String, selector: ModeSelector, target: String) async -> Bool {
        let method: String
        var params: [String: JSONValue] = ["sessionId": .string(agentSessionId)]
        switch selector.transport {
        case .sessionMode:
            method = "session/set_mode"
            params["modeId"] = .string(target)
        case .configOption(let id):
            method = "session/set_config_option"
            params["configId"] = .string(id)
            params["value"] = .string(target)
        }
        do {
            let response = try await sendRequest(key: key, method: method, params: params)
            recordThinkingConfig(key: key, response: response)
            logger.info("[ACP] mode → \(target, privacy: .public)")
            return true
        } catch {
            logger.warning("[ACP] \(method, privacy: .public) failed for mode \(target, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// Track mode changes the agent makes itself (e.g. leaving plan mode).
    func recordAgentModeUpdate(key: String, update: [String: JSONValue]) {
        let modeId = update["currentModeId"]?.stringValue ?? update["modeId"]?.stringValue
        guard let modeId else { return }
        mutateSession(key) { $0.modeSelector?.currentModeId = modeId }
    }

    func reviewWithThreadModel(_ request: PermissionReviewRequest, spec: ACPClientSpec, model: String?) async -> PermissionReview {
        if let review = PermissionReviewRules.readOnlyReview(for: request) { return review }
        let reviewer = ThreadModelPermissionReviewer(displayName: model ?? spec.displayName)
        let directory = FileManager.default.temporaryDirectory.appending(path: "rxcode-acp-review-\(UUID())")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: directory) }
            let prompt = try reviewer.prompt(for: request)
            let reply = await generatePlainResponse(prompt: prompt, model: model, spec: spec, cwd: directory.path, textOnly: true)
            return reviewer.verdict(from: reply)
        } catch {
            return reviewer.verdict(from: nil)
        }
    }
}
