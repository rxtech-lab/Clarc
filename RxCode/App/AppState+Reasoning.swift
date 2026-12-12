import Foundation
import os
import RxCodeCore

extension AppState {
    func fastModeOverride(provider: AgentProvider, model: String, in window: WindowState) -> Bool? {
        guard fastModeDefaults[provider]?[model] != nil else { return nil }
        return streamState(in: window).fastModeByModel[AgentModel.key(for: model, provider: provider)]
    }

    func setFastMode(_ enabled: Bool, provider: AgentProvider, model: String, in window: WindowState) {
        guard fastModeDefaults[provider]?[model] != nil else { return }
        updateState(window.currentSessionId ?? window.newSessionKey) {
            $0.fastModeByModel[AgentModel.key(for: model, provider: provider)] = enabled
        }
    }

    /// The thinking levels the given provider accepts.
    ///
    /// Empty while discovery is pending or when the provider has no selector.
    func reasoningLevels(for provider: AgentProvider, model: String? = nil) -> [ReasoningLevel] {
        if provider == .acp {
            guard let selection = acpSelectionParts(for: model) else { return [] }
            if let levels = acpThinkingLevelsByClient[selection.clientId]?[selection.model] {
                return levels
            }
            return acpClients.first(where: { $0.id == selection.clientId })?.thinkingLevelsByModel?[selection.model] ?? []
        }
        // Codex reports a union for Settings. Never use another model's stops.
        if provider == .codex, let model, !codexLevelsByModel.isEmpty {
            return codexLevelsByModel[model] ?? []
        }
        let levels = reasoningLevelsByProvider[provider] ?? []
        if provider == .claudeCode, let model, !claudeEffortsByModel.isEmpty {
            if let supported = claudeEffortsByModel[model] {
                return levels.filter { supported.contains($0.id) }
            }
            // Older entries can lack metadata. A model outside the catalog is unknown.
            if !claudeModels.contains(where: { $0.id == model }) { return [] }
        }
        return levels
    }

    /// True once the backend has answered for `provider` (and `model` for ACP / Codex),
    /// even if the answer was an empty list.
    func hasLoadedReasoningLevels(for provider: AgentProvider, model: String? = nil) -> Bool {
        if provider == .acp {
            guard let selection = acpSelectionParts(for: model) else { return false }
            if acpThinkingLevelsByClient[selection.clientId]?[selection.model] != nil { return true }
            return acpClients.first(where: { $0.id == selection.clientId })?.thinkingLevelsByModel?[selection.model] != nil
        }
        if provider == .codex, let model, codexLevelsByModel[model] != nil { return true }
        return reasoningLevelsByProvider[provider] != nil
    }

    /// Cache backend discovery for the picker. ACP options depend on the
    /// selected client and model.
    func loadReasoningLevels(for provider: AgentProvider, model: String? = nil, cwd: String = NSHomeDirectory()) async {
        if provider == .acp {
            guard let selection = acpSelectionParts(for: model) else { return }
            await loadACPThinkingLevels(clientId: selection.clientId, model: selection.model, cwd: cwd)
            return
        }
        guard reasoningLevelsByProvider[provider] == nil else { return }
        if provider == .claudeCode, model != nil, claudeModels.isEmpty, !AppSupport.isTestProcess {
            await loadClaudeCatalog()
        }
        let levels = await backend(for: provider).availableReasoningLevels()
        if provider == .codex, agentBackendOverrides[provider] == nil {
            codexLevelsByModel = await codex.modelReasoningLevels
            fastModeDefaults[.codex] = await codex.modelFastModeDefaults
        }
        if !levels.isEmpty || (provider != .codex && provider != .claudeCode) {
            reasoningLevelsByProvider[provider] = levels
        }
    }

    func loadACPThinkingLevels(clientId: String, model: String, cwd: String) async {
        guard acpThinkingLevelsByClient[clientId]?[model] == nil,
              let spec = acpClients.first(where: { $0.id == clientId && $0.enabled }) else { return }
        if let persisted = spec.thinkingLevelsByModel?[model] {
            acpThinkingLevelsByClient[clientId, default: [:]][model] = persisted
            return
        }
        let key = "\(clientId)::\(model)"
        if let pending = acpThinkingProbes[key] {
            if let levels = await pending.value,
               acpThinkingLevelsByClient[clientId]?[model] == nil,
               acpClients.contains(where: { $0.id == clientId && $0.enabled && $0.launch == spec.launch }) {
                recordACPThinkingLevels(levels, clientId: clientId, model: model)
            }
            return
        }
        let probe = Task { [acp] in
            try? await acp.probeThinkingLevels(spec: spec, cwd: cwd, model: model)
        }
        acpThinkingProbes[key] = probe
        let levels = await probe.value
        acpThinkingProbes[key] = nil
        if let levels,
           acpThinkingLevelsByClient[clientId]?[model] == nil,
           acpClients.contains(where: { $0.id == clientId && $0.enabled && $0.launch == spec.launch }) {
            recordACPThinkingLevels(levels, clientId: clientId, model: model)
        }
    }

    func recordACPThinkingLevels(_ levels: [ReasoningLevel], clientId: String, model: String) {
        guard let index = acpClients.firstIndex(where: { $0.id == clientId }) else { return }
        let memoryChanged = acpThinkingLevelsByClient[clientId]?[model] != levels
        let persistedChanged = acpClients[index].thinkingLevelsByModel?[model] != levels
        guard memoryChanged || persistedChanged else { return }
        if memoryChanged {
            acpThinkingLevelsByClient[clientId, default: [:]][model] = levels
        }
        if persistedChanged {
            var stored = acpClients[index].thinkingLevelsByModel ?? [:]
            stored[model] = levels
            acpClients[index].thinkingLevelsByModel = stored
            saveACPClients()
        }
        scheduleMobileSnapshotBroadcast()
    }

    /// The effort to actually send to `provider`, or `nil` if it wouldn't take it.
    func sanitizedEffort(_ effort: String?, for provider: AgentProvider, model: String? = nil) async -> String? {
        guard let effort else { return nil }
        if provider == .acp {
            guard let selection = acpSelectionParts(for: model),
                  acpClients.contains(where: { $0.id == selection.clientId && $0.enabled }) else { return nil }
            // The live session validates against the selector after changing
            // models. A discovery probe may be unavailable or out of date.
            return effort.isEmpty ? nil : effort
        }
        await loadReasoningLevels(for: provider, model: model)
        guard reasoningLevels(for: provider, model: model).contains(where: { $0.id == effort }) else {
            logger.info("[Effort] dropped \(effort, privacy: .public) — \(provider.rawValue, privacy: .public) does not accept it")
            return nil
        }
        return effort
    }

    /// Drop a session's effort when it isn't a level the provider accepts.
    func reconcileSessionEffort(in window: WindowState, provider: AgentProvider) {
        guard let effort = window.sessionEffort else { return }
        let levels = reasoningLevels(for: provider, model: effectiveModelSelection(in: window).model)
        // An empty list means the answer hasn't arrived yet (or the provider has
        // no control at all). Neither is grounds for discarding the user's pick.
        guard !levels.isEmpty, !levels.contains(where: { $0.id == effort }) else { return }
        updateSessionEffort(nil, in: window)
    }

    func effectiveSessionEffort(in window: WindowState) -> String? {
        if let effort = window.sessionEffort { return effort }
        return window.currentSessionId == nil ? rememberedProjectEffort(in: window) : nil
    }

    func effortPreferenceKey(for model: String, provider: AgentProvider) -> String {
        if provider == .acp, let parts = acpSelectionParts(for: model) {
            return AgentModel.key(for: "\(parts.clientId)::\(parts.model)", provider: .acp)
        }
        return AgentModel.key(for: model, provider: provider)
    }

    func rememberedProjectEffort(in window: WindowState) -> String? {
        guard let project = window.selectedProject else { return nil }
        let selection = effectiveModelSelection(in: window)
        let key = effortPreferenceKey(for: selection.model, provider: selection.provider)
        let rawKey = AgentModel.key(for: selection.model, provider: selection.provider)
        let efforts = project.isGlobalChat
            ? globalChatEffortsByModel
            : projects.first(where: { $0.id == project.id })?.effortsByModel
        guard let effort = efforts?[key] ?? (rawKey != key ? efforts?[rawKey] : nil) else { return nil }
        let levels = reasoningLevels(for: selection.provider, model: selection.model)
        return levels.isEmpty || levels.contains(where: { $0.id == effort }) ? effort : nil
    }

    func rememberProjectEffort(_ effort: String?, in window: WindowState) -> Bool {
        guard let project = window.selectedProject else { return false }
        let selection = effectiveModelSelection(in: window)
        let key = effortPreferenceKey(for: selection.model, provider: selection.provider)
        let rawKey = AgentModel.key(for: selection.model, provider: selection.provider)
        if project.isGlobalChat {
            if rawKey != key { globalChatEffortsByModel[rawKey] = nil }
            if globalChatEffortsByModel[key] != effort { globalChatEffortsByModel[key] = effort }
            return true
        }

        guard let index = projects.firstIndex(where: { $0.id == project.id }) else { return false }
        var efforts = projects[index].effortsByModel ?? [:]
        let needsCleanup = rawKey != key && efforts[rawKey] != nil
        guard efforts[key] != effort || needsCleanup else { return true }
        if rawKey != key { efforts[rawKey] = nil }
        efforts[key] = effort
        projects[index].effortsByModel = efforts.isEmpty ? nil : efforts
        window.selectedProject = projects[index]
        saveProjectChatPreferences()
        return true
    }

    /// Names what clearing a session's effort actually falls back to.
    ///
    /// The pickers used to call that row "Auto", which reads as "the agent
    /// decides" — it isn't. An unpinned session sends the global Settings
    /// effort, and only when that is itself unset does the agent's own default
    /// apply. Saying which of the two is in force is the difference between a
    /// row the user can reason about and one they have to test.
    ///
    /// A Settings level the provider doesn't accept is reported as the agent
    /// default, because that is what `sanitizedEffort(_:for:)` will do with it.
    func defaultEffortTitle(for provider: AgentProvider, model: String? = nil) -> String {
        guard selectedEffort != "auto",
              let level = reasoningLevels(for: provider, model: model).first(where: { $0.id == selectedEffort })
        else { return "Agent default" }
        return "Settings (\(level.displayName))"
    }
}
