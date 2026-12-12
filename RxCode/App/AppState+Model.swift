import Foundation
import os
import RxAuthSwift
import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI

extension AppState {
    // MARK: - Model

    static let availableModels = ["default", "best", "fable", "fable[1m]", "opus", "opus[1m]", "sonnet", "sonnet[1m]", "haiku"]
    static let fallbackCodexModels = ["gpt-5.4", "gpt-5.4-mini", "gpt-5.3-codex"]
    nonisolated static let defaultOpenAISummarizationEndpoint = "https://api.openai.com/v1"
    nonisolated static let openAISummarizationKeychainService = "com.idealapp.RxCode.openai-summarization"
    nonisolated static let openAISummarizationKeychainAccount = "apiKey"

    func persistSummarizationAPIKey() {
        guard !AppSupport.isTestProcess else { return }
        let trimmed = openAISummarizationAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            if trimmed.isEmpty {
                try KeychainHelper.delete(
                    service: AppState.openAISummarizationKeychainService,
                    account: activeWorkspace.openAISummarizationKeychainAccount
                )
            } else if let data = trimmed.data(using: .utf8) {
                try KeychainHelper.save(
                    data,
                    service: AppState.openAISummarizationKeychainService,
                    account: activeWorkspace.openAISummarizationKeychainAccount
                )
            }
        } catch {
            logger.warning("Failed to update OpenAI summarization API key: \(error.localizedDescription)")
        }
    }

    static var availableClaudeModels: [AgentModel] {
        availableModels.map {
            AgentModel(provider: .claudeCode, id: $0, displayName: modelDisplayName($0), description: modelDescription($0))
        }
    }

    static func availableCodexModels(_ discovered: [AgentModel]) -> [AgentModel] {
        if !discovered.isEmpty { return discovered }
        return fallbackCodexModels.map {
            AgentModel(provider: .codex, id: $0, displayName: modelDisplayName($0, provider: .codex), description: modelDescription($0, provider: .codex))
        }
    }

    func clearFlowcyModels() {
        flowcyModelRequestID = nil
        flowcyModelAccountID = nil
        flowcyModels = nil
        flowcyModelError = nil
    }

    func refreshFlowcyModels() async {
        guard isSignedIn, let account = rxUser?.id else {
            clearFlowcyModels()
            return
        }
        if flowcyModelAccountID != account { clearFlowcyModels() }
        guard flowcyModelRequestID == nil else { return }
        let requestID = UUID()
        flowcyModelRequestID = requestID
        flowcyModelAccountID = account
        flowcyModelError = nil
        defer { if flowcyModelRequestID == requestID { flowcyModelRequestID = nil } }
        do {
            let models = try await flowcyCloudBackend.fetchModels()
            try Task.checkCancellation()
            guard flowcyModelRequestID == requestID, isSignedIn, rxUser?.id == account else { return }
            if models != flowcyModels {
                flowcyModels = models
                scheduleMobileSnapshotBroadcast()
            }
        } catch {
            guard !Task.isCancelled, flowcyModelRequestID == requestID, isSignedIn, rxUser?.id == account else { return }
            flowcyModelError = error.localizedDescription
        }
    }

    private var currentFlowcyModels: [AgentModel]? {
        isSignedIn && flowcyModelAccountID == rxUser?.id ? flowcyModels : nil
    }

    static func resolvedFlowcyModel(_ model: String, catalog: [AgentModel]?) -> String {
        // Preserve saved choices during sign-in and while the first catalog request is pending.
        guard let catalog, model != AgentModel.flowcyDefaultID, !catalog.contains(where: { $0.id == model }) else { return model }
        return catalog.first?.id ?? AgentModel.flowcyDefaultID
    }

    func availableAgentModelSections(includeFlowcy: Bool = false, includeAntigravitySetup: Bool = false) -> [(id: String, title: String, provider: AgentProvider, iconURL: String?, models: [AgentModel])] {
        var sections: [(id: String, title: String, provider: AgentProvider, iconURL: String?, models: [AgentModel])] = [
            ("claudeCode", AgentProvider.claudeCode.displayNameText, .claudeCode, nil, claudeModels.isEmpty ? Self.availableClaudeModels : claudeModels),
            ("codex", AgentProvider.codex.displayNameText, .codex, nil, Self.availableCodexModels(codexModels)),
        ]

        // Surface Google Antigravity (official `agy` CLI) right alongside Claude Code and Codex.
        if let antigravity = primaryAntigravityClient, antigravity.enabled {
            if includeAntigravitySetup && !antigravitySignedIn {
                sections.append(("antigravity:setup", "Google Antigravity", .acp, antigravity.iconURL, [
                    AgentModel(
                        provider: .acp,
                        id: Self.antigravitySetupSentinelID,
                        displayName: "Sign in to Google Antigravity…",
                        description: "Sign in with Google to use Antigravity models."
                    ),
                ]))
            } else {
                appendACPClientSections(antigravity, displayTitleOverride: "Google Antigravity", into: &sections)
            }
        } else if includeAntigravitySetup {
            let registryIcon = acpRegistry?.agents.first(where: { $0.id == "antigravity-acp" })?.icon
            sections.append(("antigravity:setup", "Google Antigravity", .acp, registryIcon, [
                AgentModel(
                    provider: .acp,
                    id: Self.antigravitySetupSentinelID,
                    displayName: "Set up Google Antigravity…",
                    description: "Install Google Antigravity and sign in with Google."
                ),
            ]))
        }

        if includeFlowcy {
            let serverDefault = AgentModel(provider: .flowcy, id: AgentModel.flowcyDefaultID,
                                           displayName: "Server Default", description: "Use the default model for your Flowcy account.")
            let catalog = currentFlowcyModels ?? []
            sections.append(("flowcy", AgentProvider.flowcy.displayNameText, .flowcy, nil, catalog + [serverDefault]))
        }

        // RxCode's own agent appears once a local model is downloaded.
        if !localModels.installed.isEmpty {
            sections.append(("localAgent", AgentProvider.localAgent.displayNameText, .localAgent, nil,
                             localModels.installed.map {
                                 AgentModel(provider: .localAgent, id: $0.id, displayName: $0.displayName,
                                            description: Self.localModelDescription($0))
                             }))
        }

        #if DEBUG
        if reminderRecordingTake != nil, localModels.installed.isEmpty {
            sections.append(("localAgent", AgentProvider.localAgent.displayNameText, .localAgent, nil,
                             [AgentModel(provider: .localAgent, id: "recording-local", displayName: "Recording model")]))
        }
        #endif

        // Preserve provider groups so subscription and separately billed models
        // remain distinguishable. Selection keys still identify the ACP client.
        // Antigravity is surfaced above under the official `agy` CLI entry.
        for client in acpClients where client.enabled && !Self.isAntigravityClient(client) && !Self.isLegacyCatalogAntigravityClient(client) {
            appendACPClientSections(client, displayTitleOverride: nil, into: &sections)
        }
        return sections
    }

    private func appendACPClientSections(
        _ client: ACPClientSpec,
        displayTitleOverride: String?,
        into sections: inout [(id: String, title: String, provider: AgentProvider, iconURL: String?, models: [AgentModel])]
    ) {
        let clientTitle = displayTitleOverride ?? client.displayName
        let options = client.modelOptions.flatMap { $0.isEmpty ? nil : $0 }
            ?? client.models.map { ACPModelOption(value: $0, name: $0) }
        guard !options.isEmpty else {
            sections.append(("acp:\(client.id)", clientTitle, .acp, client.iconURL, [
                AgentModel(provider: .acp, id: "\(client.id)::", displayName: "Default", description: "ACP client \(clientTitle)"),
            ]))
            return
        }

        var groups: [(id: String?, title: String, models: [AgentModel])] = []
        for option in options {
            let group = Self.acpModelGroup(option)
            let title = group.map { "\(clientTitle) · \($0.title)" } ?? clientTitle
            let model = AgentModel(
                provider: .acp,
                id: "\(client.id)::\(option.value)",
                displayName: option.name.isEmpty ? option.value : Self.stripACPProviderPrefix(option.name),
                description: option.description ?? title
            )
            if let index = groups.firstIndex(where: { $0.id == group?.id }) {
                groups[index].models.append(model)
            } else {
                groups.append((group?.id, title, [model]))
            }
        }
        for group in groups {
            let id = group.id.map { "acp:\(client.id):group:\($0)" } ?? "acp:\(client.id)"
            sections.append((id, group.title, .acp, client.iconURL, group.models))
        }
    }

    /// The studio a model id opens in: `.chat` for every model but a
    /// downloaded local video, image, audio or decision model.
    func localStudioKind(_ id: String, provider: AgentProvider) -> LocalStudioKind {
        guard provider == .localAgent else { return .chat }
        return localModels.model(id: id)?.studioKind ?? .chat
    }

    /// Whether a model id names a downloaded local video model.
    func isLocalVideoModel(_ id: String, provider: AgentProvider) -> Bool {
        localStudioKind(id, provider: provider) == .video
    }

    /// The studio a started thread is locked to. Its history is prompts and
    /// results of that kind (clips, images, audio or decisions), which a
    /// model of another kind can't continue. A new chat is free to pick any
    /// model.
    func lockedStudioKind(in window: WindowState) -> LocalStudioKind? {
        guard window.currentSessionId != nil else { return nil }
        let selection = effectiveModelSelection(in: window)
        let kind = localStudioKind(selection.model, provider: selection.provider)
        return kind.isStudio ? kind : nil
    }

    func isVideoModelLocked(in window: WindowState) -> Bool {
        lockedStudioKind(in: window) == .video
    }

    /// The sections a window's model pickers offer: only models of the same
    /// studio once a studio thread has started, otherwise everything.
    func availableAgentModelSections(in window: WindowState) -> [(id: String, title: String, provider: AgentProvider, iconURL: String?, models: [AgentModel])] {
        let sections = availableAgentModelSections(includeFlowcy: true, includeAntigravitySetup: true)
        guard let kind = lockedStudioKind(in: window) else { return sections }
        return sections.compactMap { section in
            let models = section.models.filter { localStudioKind($0.id, provider: $0.provider) == kind }
            return models.isEmpty ? nil : (section.id, section.title, section.provider, section.iconURL, models)
        }
    }

    /// False for a model of another kind while a studio thread is locked.
    func canSelectModel(_ model: String, provider: AgentProvider, in window: WindowState) -> Bool {
        guard let kind = lockedStudioKind(in: window), localStudioKind(model, provider: provider) != kind else { return true }
        logger.info("[Model] ignored switch to \(model, privacy: .public): \(kind.rawValue, privacy: .public) threads only take \(kind.rawValue, privacy: .public) models")
        return false
    }

    func setDefaultAgentProvider(_ provider: AgentProvider) {
        guard provider != selectedAgentProvider else { return }

        selectedAgentProvider = provider
        if let model = availableAgentModelSections(includeFlowcy: true)
            .first(where: { $0.provider == provider })?
            .models
            .first?
            .id
        {
            selectedModel = model
        }
    }

    func isModelAvailable(_ model: String, provider: AgentProvider) -> Bool {
        availableAgentModelSections(includeFlowcy: true)
            .flatMap(\.models)
            .contains { $0.provider == provider && $0.id == model }
    }

    func projectDefaultModelSelection(for project: Project?) -> (provider: AgentProvider, model: String)? {
        guard let project,
              let provider = project.isGlobalChat ? globalChatLastAgentProvider : project.lastAgentProvider,
              let model = project.isGlobalChat ? globalChatLastModel : project.lastModel
        else {
            return nil
        }
        if provider == .flowcy { return (.flowcy, Self.resolvedFlowcyModel(model, catalog: currentFlowcyModels)) }
        return isModelAvailable(model, provider: provider) ? (provider, model) : nil
    }

    func defaultModelSelection(for project: Project?) -> (provider: AgentProvider, model: String) {
        if let selection = projectDefaultModelSelection(for: project) { return selection }
        let model = selectedAgentProvider == .flowcy ? Self.resolvedFlowcyModel(selectedModel, catalog: currentFlowcyModels) : selectedModel
        return (selectedAgentProvider, model)
    }

    func fallbackModel(for provider: AgentProvider, project: Project?) -> String {
        if let projectSelection = projectDefaultModelSelection(for: project),
           projectSelection.provider == provider {
            return projectSelection.model
        }
        if selectedAgentProvider == provider {
            return defaultModelSelection(for: nil).model
        }
        return availableAgentModelSections(includeFlowcy: true)
            .first { $0.provider == provider }?
            .models
            .first?
            .id ?? selectedModel
    }

    func effectiveModelSelection(in window: WindowState) -> (provider: AgentProvider, model: String) {
        if let provider = window.sessionAgentProvider {
            return (provider, window.sessionModel ?? fallbackModel(for: provider, project: window.selectedProject))
        }
        if let model = window.sessionModel {
            return (selectedAgentProvider, model)
        }
        return defaultModelSelection(for: window.selectedProject)
    }

    func rememberProjectModelSelection(_ model: String, provider: AgentProvider, in window: WindowState) {
        if window.selectedProject?.isGlobalChat == true {
            globalChatLastAgentProvider = provider
            globalChatLastModel = model
            return
        }

        guard let project = window.selectedProject,
              let index = projects.firstIndex(where: { $0.id == project.id })
        else {
            return
        }

        guard projects[index].lastAgentProvider != provider || projects[index].lastModel != model else {
            return
        }

        projects[index].lastAgentProvider = provider
        projects[index].lastModel = model
        window.selectedProject = projects[index]
        saveProjectChatPreferences()
    }

    /// Sets the model for the current session and persists it in the session state.
    func setSessionModel(_ model: String, provider: AgentProvider? = nil, in window: WindowState) {
        if model == Self.antigravitySetupSentinelID {
            window.showAntigravitySetup = true
            return
        }
        let previous = effectiveModelSelection(in: window)
        let resolvedProvider = provider ?? previous.provider
        guard canSelectModel(model, provider: resolvedProvider, in: window) else { return }
        let acpParts = resolvedProvider == .acp ? acpSelectionParts(for: model) : nil
        if let acpParts {
            selectedACPClientId = acpParts.clientId
        }
        let modelChanged = previous.provider != resolvedProvider || previous.model != model
        window.sessionAgentProvider = resolvedProvider
        window.sessionModel = model
        if modelChanged {
            window.sessionEffort = window.currentSessionId == nil ? nil : rememberedProjectEffort(in: window)
        }
        let key = window.currentSessionId ?? window.newSessionKey
        rememberProjectModelSelection(model, provider: resolvedProvider, in: window)
        updateState(key) { state in
            state.agentProvider = resolvedProvider
            state.model = model
            if modelChanged { state.setEffort(window.sessionEffort) }
            state.acpClientId = acpParts?.clientId
            // Drop the cached CLI-reported name so the status line reflects the
            // user's choice immediately; the next system event will refill it.
            state.activeModelName = nil
        }
    }

    /// Sets only the active client for the current session. The model is resolved to the
    /// current default for that client when possible, otherwise the first available model.
    func setSessionProvider(_ provider: AgentProvider, in window: WindowState) {
        let current = effectiveModelSelection(in: window)
        if provider == .acp {
            let state = streamState(in: window)
            let currentIsAntigravity = current.provider == .acp && isAntigravitySelection(
                model: current.model,
                clientID: state.acpClientId,
                sessionIsAntigravity: state.acpIsAntigravity
            )
            if let nonAntigravityModel = availableAgentModelSections(includeFlowcy: false)
                .first(where: { section in
                    section.provider == .acp
                        && section.id != "antigravity:setup"
                        && !isAntigravitySelection(model: section.models.first?.id)
                })?
                .models
                .first?
                .id
            {
                if currentIsAntigravity || current.provider != .acp {
                    setSessionModel(nonAntigravityModel, provider: .acp, in: window)
                    return
                }
            } else if current.provider == .acp {
                return
            }
        }
        guard provider != current.provider else { return }

        let model = fallbackModel(for: provider, project: window.selectedProject)
        setSessionModel(model, provider: provider, in: window)
    }

    func modelDisplayName(for model: String, provider: AgentProvider, in window: WindowState) -> String {
        // The local agent reports its raw model id; keep the friendly label instead.
        if provider != .localAgent && provider != .flowcy, let active = activeModelName(in: window) {
            return active
        }
        return modelDisplayLabel(model, provider: provider)
    }

    /// Remembers a user pick for this model and applies it to the current chat.
    func setSessionEffort(_ effort: String?, in window: WindowState) {
        let remembered = rememberProjectEffort(effort, in: window)
        // Drafts follow the preference for whichever model they resolve to.
        updateSessionEffort(window.currentSessionId == nil && remembered ? nil : effort, in: window)
    }

    /// Applies a session-only effort for model compatibility or automated runs.
    func updateSessionEffort(_ effort: String?, in window: WindowState) {
        window.sessionEffort = effort
        let key = window.currentSessionId ?? window.newSessionKey
        updateState(key) { $0.setEffort(effort) }
    }

    static func localModelDescription(_ model: LocalModelInfo) -> String {
        [LocalModelFormat.parameters(model.parameterCount).map { "\($0) parameters" },
         LocalModelFormat.bytes(model.sizeBytes), "by \(model.author)"]
            .compactMap { $0 }
            .joined(separator: " · ")
    }

    /// Splits an ACP model key `<clientId>::<model>` into its parts.
    static func splitACPModelKey(_ key: String) -> (clientId: String, model: String)? {
        let parts = key.components(separatedBy: "::")
        guard parts.count == 2 else { return nil }
        return (parts[0], parts[1])
    }

    func acpSelectionParts(for model: String?) -> (clientId: String, model: String)? {
        guard let model, !model.isEmpty else { return nil }
        if let parts = Self.splitACPModelKey(model) {
            if parts.clientId.lowercased() == "antigravity-acp",
               !acpClients.contains(where: { $0.id == parts.clientId }) {
                return (Self.antigravityCanonicalClientID, parts.model)
            }
            return parts
        }
        if model.lowercased() == "antigravity-acp",
           !acpClients.contains(where: { $0.id == model }) {
            return (Self.antigravityCanonicalClientID, "")
        }
        if acpClients.contains(where: { $0.id == model }) {
            return (model, "")
        }
        if !selectedACPClientId.isEmpty {
            return (selectedACPClientId, model)
        }
        if let client = acpClients.first(where: { $0.enabled && ($0.modelOptions?.contains(where: { $0.value == model }) ?? false) }) {
            return (client.id, model)
        }
        if let client = acpClients.first(where: { $0.enabled && $0.models.contains(model) }) {
            return (client.id, model)
        }
        return nil
    }

    func acpModelDisplayName(client: ACPClientSpec, model: String) -> String {
        if model.isEmpty {
            return "Default"
        }
        if let option = client.modelOptions?.first(where: { $0.value == model }),
           !option.name.isEmpty
        {
            let name = Self.stripACPProviderPrefix(option.name)
            if let group = Self.acpModelGroup(option) {
                return "\(group.title) · \(name)"
            }
            return name
        }
        return model
    }

    /// Older saved options lack group metadata but often retain provider-prefixed names.
    static func acpModelGroup(_ option: ACPModelOption) -> (id: String, title: String)? {
        if let id = option.groupId, !id.isEmpty {
            let name = option.groupName.flatMap { $0.isEmpty ? nil : $0 } ?? id
            return (id, name)
        }
        if let name = option.groupName, !name.isEmpty { return (name, name) }
        // OpenCode IDs identify the billing provider even in older cached lists.
        let components = option.value.split(separator: "/", maxSplits: 1)
        if components.count == 2 {
            switch components[0] {
            case "opencode-go": return ("opencode-go", "OpenCode Go")
            case "opencode": return ("opencode", "OpenCode Zen")
            default: break
            }
        }
        if option.name != option.value, let slash = option.name.firstIndex(of: "/") {
            let prefix = option.name[..<slash].trimmingCharacters(in: .whitespaces)
            if !prefix.isEmpty { return (prefix, prefix) }
        }
        return nil
    }

    /// Drops the leading `<provider>/` segment from an ACP model option name
    /// when the picker already shows the provider group. Example:
    /// `"OpenCode Zen/MiniMax M2.5 Free"` → `"MiniMax M2.5 Free"`. Names
    /// without a `/` are returned unchanged.
    static func stripACPProviderPrefix(_ name: String) -> String {
        guard let slash = name.lastIndex(of: "/") else { return name }
        let tail = name[name.index(after: slash)...].trimmingCharacters(in: .whitespaces)
        return tail.isEmpty ? name : String(tail)
    }

    func linkedThreadLabel(for summary: ChatSession.Summary) -> String? {
        if summary.benchmarkID != nil { return String(localized: "Benchmark") }
        guard summary.implementationParentID != nil, let model = summary.model else { return summary.threadLabel }
        return "\(ChatSession.implementationLabel) · \(modelDisplayLabel(model, provider: summary.agentProvider))"
    }

    /// Human-readable label for a model id, resolving ACP keys (`<clientId>::<model>`)
    /// to the client's display name plus the underlying model id ("Default" when empty).
    func modelDisplayLabel(_ model: String, provider: AgentProvider) -> String {
        if provider == .flowcy {
            if model == AgentModel.flowcyDefaultID { return "Flowcy · Server Default" }
            if let info = currentFlowcyModels?.first(where: { $0.id == model }) { return info.displayName }
            return model
        }
        if provider == .acp, let parts = acpSelectionParts(for: model) {
            guard let client = acpClients.first(where: { $0.id == parts.clientId }) else {
                return parts.model.isEmpty ? "ACP · Default" : "ACP · \(parts.model)"
            }
            return "\(client.displayName) · \(acpModelDisplayName(client: client, model: parts.model))"
        }
        if provider == .localAgent {
            if let info = localModels.installed.first(where: { $0.id == model }) { return info.displayName }
            // Not installed (anymore): show the file or repo name without its path or extension.
            let name = model.split(separator: "/").last.map(String.init) ?? model
            return name.hasSuffix(".gguf") ? String(name.dropLast(5)) : name
        }
        return Self.modelDisplayName(model, provider: provider)
    }

    static func modelDisplayName(_ model: String) -> String {
        modelDisplayName(model, provider: .claudeCode)
    }

    static func modelDisplayName(_ model: String, provider: AgentProvider) -> String {
        if provider == .codex {
            return model
                .replacingOccurrences(of: "-", with: " ")
                .split(separator: " ")
                .map { part in
                    part.uppercased().hasPrefix("GPT") ? part.uppercased() : part.capitalized
                }
                .joined(separator: " ")
        }
        switch model {
        case "default": return "Default"
        case "best": return "Best"
        case "fable": return "Fable"
        case "fable[1m]": return "Fable 1M"
        case "opus": return "Opus"
        case "opus[1m]": return "Opus 1M"
        case "sonnet": return "Sonnet"
        case "sonnet[1m]": return "Sonnet 1M"
        case "haiku": return "Haiku"
        default: return model.capitalized
        }
    }

    static func modelDescription(_ model: String) -> String {
        modelDescription(model, provider: .claudeCode)
    }

    static func modelDescription(_ model: String, provider: AgentProvider) -> String {
        if provider == .codex {
            switch model {
            case "gpt-5.4": return "Balanced Codex model for everyday coding."
            case "gpt-5.4-mini": return "Fast Codex model for lighter coding tasks."
            case "gpt-5.3-codex": return "Codex-optimized coding model."
            default: return "Codex model served by the Codex app-server."
            }
        }
        let key: String
        switch model {
        case "default": key = "model.desc.default"
        case "best": key = "model.desc.best"
        case "fable": key = "model.desc.fable"
        case "fable[1m]": key = "model.desc.fable1m"
        case "opus": key = "model.desc.opus"
        case "opus[1m]": key = "model.desc.opus1m"
        case "sonnet": key = "model.desc.sonnet"
        case "sonnet[1m]": key = "model.desc.sonnet1m"
        case "haiku": key = "model.desc.haiku"
        default: return ""
        }
        return NSLocalizedString(key, comment: "")
    }

    /// Every level any provider accepts, deduplicated in ascending order.
    ///
    /// Only for the *global default* in Settings, which is chosen before a
    /// provider is known. Anything scoped to a thread asks that thread's
    /// backend via `reasoningLevels(for:)` — Claude and Codex do not accept the
    /// same values, so the union is wrong for both individually.
    var availableEfforts: [String] {
        let acpLevels = acpClients
            .filter(\.enabled)
            .flatMap { client in
                (acpThinkingLevelsByClient[client.id] ?? client.thinkingLevelsByModel ?? [:])
                    .sorted { $0.key < $1.key }
                    .flatMap(\.value)
            }
        let ordered = reasoningLevels(for: .codex) + reasoningLevels(for: .claudeCode) + acpLevels
        var seen: Set<String> = []
        return ordered.map(\.id).filter { seen.insert($0).inserted }
    }

    static func permissionModeDescription(_ mode: PermissionMode) -> String {
        switch mode {
        case .default:
            return String(localized: "Ask before edits, commands, and MCP tools.")
        case .acceptEdits:
            return String(localized: "Apply file edits without asking. Ask before commands and MCP tools.")
        case .plan:
            return String(localized: "Read and plan only. No edits or commands.")
        case .auto:
            return String(localized: "Safe actions run and risky ones ask first. Claude and Codex judge this with their own auto modes. ACP agents use their own auto mode when they have one, otherwise RxCode's Auto Review.")
        case .bypassPermissions:
            return String(localized: "Run every action without asking.")
        }
    }

    static func effortDescription(_ effort: String) -> String {
        let key: String
        switch effort {
        case "auto": key = "effort.desc.auto"
        case "low": key = "effort.desc.low"
        case "medium": key = "effort.desc.medium"
        case "high": key = "effort.desc.high"
        case "xhigh": key = "effort.desc.xhigh"
        case "max": key = "effort.desc.max"
        default: return ""
        }
        return NSLocalizedString(key, comment: "")
    }
}
