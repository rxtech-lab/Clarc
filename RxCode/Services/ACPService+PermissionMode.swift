import Foundation
import RxCodeCore
import os

// MARK: - Permission Modes

extension ACPService {

    /// How an ACP agent exposes its session mode, discovered from `session/new` / `session/resume`.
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
        let autoModeName: String?
        let acceptEditsModeId: String?
        let planModeId: String?
        let bypassModeId: String?
        /// The mode restored when RxCode handles approvals itself.
        let baselineModeId: String?
        var currentModeId: String?

        var isAutoActive: Bool {
            autoModeId != nil && currentModeId == autoModeId
        }

        /// Modes that can be offered in the UI for this ACP agent.
        /// Hides modes the installation does not support (for example, Bypass
        /// on official `agy acp` 1.5.29 which omits `yolo`/`bypass`).
        var supportedPermissionModes: [PermissionMode] {
            var modes: [PermissionMode] = []
            if baselineModeId != nil {
                modes.append(.default)
            }
            if acceptEditsModeId != nil {
                modes.append(.acceptEdits)
            }
            if autoModeId != nil || baselineModeId != nil {
                modes.append(.auto)
            }
            if bypassModeId != nil, baselineModeId != nil {
                modes.append(.bypassPermissions)
            }
            return modes.isEmpty ? [.default] : modes
        }

        /// Maps an agent mode id back to RxCode's `PermissionMode`.
        func permissionMode(forModeId modeId: String?) -> PermissionMode? {
            guard let modeId else { return nil }
            if let autoModeId, modeId == autoModeId { return .auto }
            if let acceptEditsModeId, modeId == acceptEditsModeId { return .acceptEdits }
            if let bypassModeId, modeId == bypassModeId { return .bypassPermissions }
            if let planModeId, modeId == planModeId { return .plan }
            if let baselineModeId, modeId == baselineModeId { return .default }
            return nil
        }
    }

    /// True for the mode an agent names "auto" (Claude's classifier mode, codex-acp's
    /// workspace-write preset, Antigravity's native Auto mode). Matches the id or display name.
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
        let autoEntry = modes.first {
            isAutoMode(id: $0[idKey]?.stringValue, name: $0["name"]?.stringValue)
        }
        let auto = autoEntry?[idKey]?.stringValue
        let autoName = autoEntry?["name"]?.stringValue
        func findMode(_ names: Set<String>) -> String? {
            modes.first { mode in
                [mode[idKey]?.stringValue, mode["name"]?.stringValue]
                    .compactMap { $0?.lowercased() }
                    .contains(where: names.contains)
            }?[idKey]?.stringValue
        }
        let acceptEdits = findMode(["accept-edits", "acceptedits", "auto_edit", "auto-edit", "accept edits"])
        let plan = findMode(["plan", "plan mode"])
        let bypass = findMode(["bypasspermissions", "bypass", "full-access", "full access", "yolo"])
        let ask = findMode(["default", "ask", "manual", "normal", "confirm"])
        let baseline = ask ?? (current == auto || current == bypass || current == acceptEdits || current == plan
            ? findMode(["read-only", "read only"])
            : current)
        return ModeSelector(
            transport: transport,
            autoModeId: auto,
            autoModeName: autoName,
            acceptEditsModeId: acceptEdits,
            planModeId: plan,
            bypassModeId: bypass,
            baselineModeId: baseline,
            currentModeId: current
        )
    }

    nonisolated static func targetModeId(for mode: PermissionMode, selector: ModeSelector,
                                         useThreadModel: Bool = false) -> String? {
        switch mode {
        case .auto:
            if !useThreadModel, let auto = selector.autoModeId { return auto }
            return selector.baselineModeId
        case .acceptEdits:
            if let acceptEdits = selector.acceptEditsModeId { return acceptEdits }
            return selector.baselineModeId
        case .plan:
            if let plan = selector.planModeId { return plan }
            return selector.baselineModeId
        case .bypassPermissions:
            if selector.baselineModeId != nil, let bypass = selector.bypassModeId { return bypass }
            return selector.baselineModeId
        case .default:
            return selector.baselineModeId
        }
    }

    func updatePermissionMode(streamId: UUID, mode: PermissionMode) async -> [String] {
        guard turnTasks[streamId] != nil else { return [] }
        permissionModeOverrides[streamId] = mode
        guard let key = streamToKey[streamId], sessions[key]?.currentStreamId == streamId else { return [] }
        mutateSession(key) {
            $0.permissionMode = mode
            $0.modeConfirmationFailed = false
        }
        if sessions[key]?.acceptingUpdates == true {
            Task { _ = await applyPermissionMode(key: key, streamId: streamId) }
        }
        // Switching from Manual to Auto leaves any approval already on screen
        // pending for the user to resolve. Only Bypass auto-approves queued prompts.
        return mode == .bypassPermissions ? bypassPendingPermissions(key: key) : []
    }

    /// Serialize native mode changes and re-read the desired mode after each
    /// reply so a change during startup or an active prompt takes effect.
    /// Returns `true` when the desired mode is confirmed (or the agent exposes
    /// no native mode selector); returns `false` when mode confirmation failed.
    @discardableResult
    func applyPermissionMode(key: String, streamId: UUID, forceReapply: Bool = false) async -> Bool {
        guard let entry = sessions[key], entry.currentStreamId == streamId,
              !entry.applyingPermissionMode, let agentSessionId = entry.agentSessionId else {
            return true
        }
        guard entry.modeSelector != nil else {
            return true
        }
        mutateSession(key) { $0.applyingPermissionMode = true }
        defer {
            if sessions[key]?.currentStreamId == streamId {
                mutateSession(key) { $0.applyingPermissionMode = false }
            }
        }
        var firstIteration = true
        while let current = sessions[key], current.currentStreamId == streamId, !current.cancellationRequested,
              let selector = current.modeSelector {
            let mustApply = (firstIteration && (forceReapply || current.needsModeReapply))
            firstIteration = false
            guard let target = Self.targetModeId(for: current.permissionMode, selector: selector,
                                                 useThreadModel: current.useThreadModelForAutoReview) else {
                emitModeState(key: key, modeSwitchFailed: false, failureMessage: nil, holdNextPrompt: false)
                return true
            }
            if !mustApply, target == selector.currentModeId {
                let confirmed = resolvedConfirmedPermissionMode(for: current, modeId: selector.currentModeId)
                mutateSession(key) {
                    $0.lastConfirmedMode = confirmed
                    $0.needsModeReapply = false
                    $0.modeConfirmationFailed = false
                }
                emitModeState(key: key, modeSwitchFailed: false, failureMessage: nil, holdNextPrompt: false)
                return true
            }

            let previousModeId = selector.currentModeId
            // If the turn stops before the acknowledgement, the next one sends
            // its desired mode again instead of relying on the cached value.
            mutateSession(key) { $0.modeSelector?.currentModeId = nil }
            let outcome = await setNativeMode(key: key, agentSessionId: agentSessionId, selector: selector, target: target)
            guard sessions[key]?.currentStreamId == streamId else { return outcome.applied }

            if outcome.applied {
                let confirmedId = outcome.confirmedModeId ?? target
                let confirmedMode = resolvedConfirmedPermissionMode(for: sessions[key] ?? current, modeId: confirmedId)
                mutateSession(key) {
                    $0.modeSelector?.currentModeId = confirmedId
                    $0.lastConfirmedMode = confirmedMode
                    $0.needsModeReapply = false
                    $0.modeConfirmationFailed = false
                }
                emitModeState(key: key, modeSwitchFailed: false, failureMessage: nil, holdNextPrompt: false)
            } else {
                let fallbackId = outcome.confirmedModeId ?? previousModeId
                let fallbackMode = resolvedConfirmedPermissionMode(for: sessions[key] ?? current, modeId: fallbackId)
                let holdPrompt = current.permissionMode == .default
                mutateSession(key) {
                    $0.modeSelector?.currentModeId = fallbackId
                    $0.lastConfirmedMode = fallbackMode
                    $0.modeConfirmationFailed = true
                    $0.needsModeReapply = true
                }
                emitModeState(
                    key: key,
                    modeSwitchFailed: true,
                    failureMessage: outcome.errorMessage ?? "Could not confirm \(current.permissionMode.displayNameText) mode.",
                    holdNextPrompt: holdPrompt
                )
                if sessions[key]?.permissionMode == current.permissionMode {
                    return false
                }
            }
        }
        return true
    }

    private struct NativeModeResult {
        let applied: Bool
        let confirmedModeId: String?
        let errorMessage: String?
    }

    private func setNativeMode(key: String, agentSessionId: String, selector: ModeSelector, target: String) async -> NativeModeResult {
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
            let reportedId = Self.parseModeSelector(from: response)?.currentModeId
                ?? response["currentModeId"]?.stringValue
                ?? response["modeId"]?.stringValue
            if let reportedId, reportedId != target {
                logger.warning("[ACP] \(method, privacy: .public) confirmed \(reportedId, privacy: .public) instead of requested \(target, privacy: .public)")
                return NativeModeResult(
                    applied: false,
                    confirmedModeId: reportedId,
                    errorMessage: "Agent remained in \(reportedId) mode instead of switching to \(target)."
                )
            }
            logger.info("[ACP] mode → \(target, privacy: .public)")
            return NativeModeResult(applied: true, confirmedModeId: reportedId ?? target, errorMessage: nil)
        } catch {
            logger.warning("[ACP] \(method, privacy: .public) failed for mode \(target, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return NativeModeResult(applied: false, confirmedModeId: nil, errorMessage: error.localizedDescription)
        }
    }

    /// Track mode changes the agent makes itself (e.g. leaving plan mode).
    func recordAgentModeUpdate(key: String, update: [String: JSONValue]) {
        let modeId = update["currentModeId"]?.stringValue ?? update["modeId"]?.stringValue
        guard let modeId else { return }
        mutateSession(key) {
            $0.modeSelector?.currentModeId = modeId
            $0.lastConfirmedMode = resolvedConfirmedPermissionMode(for: $0, modeId: modeId)
        }
        emitModeState(key: key, modeSwitchFailed: false, failureMessage: nil, holdNextPrompt: false)
    }

    private func resolvedConfirmedPermissionMode(for entry: SessionEntry, modeId: String?) -> PermissionMode? {
        guard let selector = entry.modeSelector else { return entry.permissionMode }
        guard let mapped = selector.permissionMode(forModeId: modeId) else { return entry.lastConfirmedMode }
        // When the agent runs in its baseline mode because RxCode handles Auto
        // Review or Accept Edits in-process, report the effective active mode.
        if mapped == .default {
            if entry.permissionMode == .auto, selector.autoModeId == nil || entry.useThreadModelForAutoReview {
                return .auto
            }
            if entry.permissionMode == .acceptEdits, selector.acceptEditsModeId == nil {
                return .acceptEdits
            }
        }
        return mapped
    }

    func emitModeState(key: String, modeSwitchFailed: Bool, failureMessage: String?, holdNextPrompt: Bool) {
        guard let entry = sessions[key], !entry.isEphemeral,
              let selector = entry.modeSelector else { return }
        let hasNativeAuto = selector.autoModeId != nil && !entry.useThreadModelForAutoReview
        let confirmed = entry.lastConfirmedMode ?? resolvedConfirmedPermissionMode(for: entry, modeId: selector.currentModeId)
        let event = ACPModeStateEvent(
            clientId: entry.spec.id,
            availableModes: selector.supportedPermissionModes,
            confirmedMode: confirmed,
            hasNativeAuto: hasNativeAuto,
            nativeAutoName: selector.autoModeName,
            isAntigravity: Self.isAntigravityClient(entry.spec),
            modeSwitchFailed: modeSwitchFailed,
            failureMessage: failureMessage,
            holdNextPromptForManualConfirmation: holdNextPrompt
        )
        entry.continuation?.yield(.acpModeStateChanged(event))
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
