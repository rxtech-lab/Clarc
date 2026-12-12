import Foundation
import os
import RxAgentClients
import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI

extension AppState {

    // MARK: - Agent Backends

    /// Looks up the `AgentBackend` for the given provider. Used by
    /// `processStream`/`cancel`/`finalize` to dispatch via the unified
    /// protocol instead of switching on the enum directly. Tests can
    /// populate `agentBackendOverrides` to substitute a mock for any
    /// provider; production code never sets this.
    func backend(for provider: AgentProvider) -> any AgentBackend {
        if let override = agentBackendOverrides[provider] { return override }
        switch provider {
        case .claudeCode: return claude
        case .codex: return codex
        case .acp: return acp
        case .localAgent: return localAgentBackend
        case .flowcy: return flowcyCloudBackend
        }
    }

    func backend(for provider: AgentProvider, streamID: UUID?) -> any AgentBackend {
        streamID.flatMap { activeTurnBackends[$0] } ?? backend(for: provider)
    }

    func backendStreamID(_ turnID: UUID) -> UUID {
        fallbackAttemptIDs[turnID] ?? turnID
    }

    // MARK: - ACP Actions

    func loadACPClientsFromDisk() async {
        let loaded = await persistence.loadACPClients()
        acpClients = loaded
        pruneLegacyAntigravityCatalogClients()
        var hydratedAny = false
        for client in acpClients {
            if let persisted = client.thinkingLevelsByModel, !persisted.isEmpty {
                acpThinkingLevelsByClient[client.id] = persisted
                hydratedAny = true
            }
        }
        if hydratedAny {
            scheduleMobileSnapshotBroadcast()
        }
    }

    func saveACPClients() {
        let previous = acpClientsSaveTask
        previous?.cancel()
        acpClientsSaveTask = Task { [weak self] in
            await previous?.value
            guard let self, !Task.isCancelled else { return }
            let clients = acpClients
            try? await persistence.saveACPClients(clients)
        }
    }

    func refreshACPRegistry(forceRefresh: Bool = false) async {
        acpRegistryLoading = true
        defer { acpRegistryLoading = false }
        let snapshotURL = persistence.acpRegistrySnapshotURL()
        if let reg = await acpRegistryService.fetchRegistry(forceRefresh: forceRefresh, snapshotURL: snapshotURL) {
            acpRegistry = reg
        }
    }

    func addACPClient(_ spec: ACPClientSpec) {
        acpClients.append(spec)
        if let persisted = spec.thinkingLevelsByModel, !persisted.isEmpty {
            acpThinkingLevelsByClient[spec.id] = persisted
        }
        saveACPClients()
        reconcileACPUsageIntegrations()
        Task { await refreshUsagePlugins() }
    }

    func updateACPClient(_ spec: ACPClientSpec) {
        guard let idx = acpClients.firstIndex(where: { $0.id == spec.id }) else { return }
        let previous = acpClients[idx]
        let launchChanged = previous.launch != spec.launch
            || previous.extraArgs != spec.extraArgs
            || previous.extraEnv != spec.extraEnv
            || previous.installedVersion != spec.installedVersion
        var updated = spec
        if launchChanged {
            acpThinkingLevelsByClient[spec.id] = nil
            if updated.thinkingLevelsByModel == previous.thinkingLevelsByModel {
                updated.thinkingLevelsByModel = nil
            }
        } else if updated.thinkingLevelsByModel == nil {
            updated.thinkingLevelsByModel = previous.thinkingLevelsByModel
        }
        if let persisted = updated.thinkingLevelsByModel, !persisted.isEmpty {
            acpThinkingLevelsByClient[spec.id] = persisted
        }
        acpClients[idx] = updated
        saveACPClients()
        reconcileACPUsageIntegrations()
        Task { await refreshUsagePlugins() }
    }

    func removeACPClient(id: String, uninstallManagedBinary: Bool = true) {
        if uninstallManagedBinary, let removed = acpClients.first(where: { $0.id == id }) {
            // Clean up the on-disk install if this client owns a binary
            // under the installer's managed root.
            if case .binary(let path, _, _) = removed.launch,
               let registryId = removed.registryId,
               ACPInstallerService.isManaged(path: path)
            {
                Task.detached { await ACPInstallerService.shared.uninstall(registryId: registryId) }
            }
        }
        acpClients.removeAll { $0.id == id }
        acpThinkingLevelsByClient[id] = nil
        let usageIDs = Set(usageDashboard.integrations.filter { $0.pluginID.hasPrefix("acp-") && $0.resource == id }.map(\.id))
        usageDashboard.integrations.removeAll { usageIDs.contains($0.id) }
        usageDashboard.cards.removeAll { usageIDs.contains($0.integrationID) }
        usageDashboard.snapshots.removeAll { usageIDs.contains($0.id) }
        Task { await persistUsageDashboard() }
        if selectedACPClientId == id { selectedACPClientId = "" }
        saveACPClients()
    }

    /// Installs an ACP client from a registry entry. Tries the platform's
    /// declared binary distribution first (downloading and extracting it),
    /// then falls back to whatever else the registry declares (`npx`/`uvx`).
    /// After install, probes the agent (`initialize` + `session/new`) to
    /// populate the model picker from its advertised `configOptions`.
    func installACPClient(
        from agent: ACPRegistryAgent, version: String? = nil,
        progress: (@Sendable (ACPInstallerService.Progress) -> Void)? = nil
    ) async throws -> ACPClientSpec {
        if agent.id.lowercased() == "antigravity-acp" {
            throw AntigravityRuntime.RuntimeError.unsupportedAction(
                "Install Google Antigravity using the official `agy` CLI instead of the legacy ACP catalog client."
            )
        }
        let selectedVersion = version ?? agent.version
        let launch = try await resolveLaunch(for: agent, version: selectedVersion, progress: progress)
        let spec = ACPClientSpec(
            registryId: agent.id,
            installedVersion: selectedVersion,
            displayName: agent.name,
            launch: launch,
            iconURL: agent.icon
        )
        progress?(ACPInstallerService.Progress(phase: .preparing))
        return try await preparedInstalledSpec(spec, agentId: agent.id)
    }

    /// Install a newer registry release while retaining the user's client
    /// identity, enablement, model override, arguments, and environment.
    func updateACPClient(
        id: String, from agent: ACPRegistryAgent, version: String? = nil,
        progress: (@Sendable (ACPInstallerService.Progress) -> Void)? = nil
    ) async throws {
        guard let current = acpClients.first(where: { $0.id == id }),
              current.registryId == agent.id else { return }
        let selectedVersion = version ?? agent.version
        let launch = try await resolveLaunch(for: agent, version: selectedVersion, progress: progress)
        var updated = current
        updated.launch = launch
        updated.installedVersion = selectedVersion
        updated.iconURL = agent.icon
        progress?(ACPInstallerService.Progress(phase: .preparing))
        updated = try await preparedInstalledSpec(updated, agentId: agent.id)
        updateACPClient(updated)
    }

    /// A package launch must actually start the selected release before its
    /// version is recorded. A missing model selector is still a valid probe.
    func preparedInstalledSpec(_ spec: ACPClientSpec, agentId: String) async throws -> ACPClientSpec {
        switch spec.launch {
        case .npx, .uvx:
            var result = spec
            let catalog = try await acp.probeModelCatalog(
                spec: spec, cwd: NSHomeDirectory(),
                timeout: .seconds(90), allowSessionFailure: true
            )
            result.modelConfigId = catalog.model?.configId
            result.models = catalog.model?.options.map(\.value) ?? []
            result.modelOptions = catalog.model?.options
            result.thinkingLevelsByModel = catalog.thinkingLevelsByModel.isEmpty ? nil : catalog.thinkingLevelsByModel
            return result
        case .binary, .custom:
            return await probedSpec(spec, agentId: agentId)
        }
    }

    /// Sign-in methods the client advertises in its `initialize` response.
    func acpAuthMethods(for id: String) async throws -> [ACPAuthMethod] {
        guard let spec = acpClients.first(where: { $0.id == id }) else { return [] }
        return try await acp.authMethods(spec: spec, cwd: NSHomeDirectory())
    }

    func acpClientSupportsLogout(_ spec: ACPClientSpec) async -> Bool {
        if isOpenCodeClient(spec) || ACPService.isCursorClient(spec) { return true }
        if (try? await acp.supportsLogout(spec: spec, cwd: NSHomeDirectory())) == true { return true }
        let methods = (try? await acp.authMethods(spec: spec, cwd: NSHomeDirectory())) ?? []
        return !storedACPAuthVariableNames(spec: spec, methods: methods).isEmpty
    }

    func acpCursorTerminalLogout(id: String) async throws -> InteractiveTerminalState {
        guard let spec = acpClients.first(where: { $0.id == id }) else {
            throw ACPError.protocolMismatch("The ACP client is no longer installed.")
        }
        return try await acp.cursorTerminalLogout(spec: spec)
    }

    func completeACPTerminalLogout(id: String) async {
        await acp.retireSessions(clientId: id)
        guard let index = acpClients.firstIndex(where: { $0.id == id }) else { return }
        acpClients[index].authMethodId = nil
        saveACPClients()
    }

    /// Returns true when the user must finish provider selection in Terminal.
    func signOutACPClient(id: String) async throws -> Bool {
        guard let spec = acpClients.first(where: { $0.id == id }) else { return false }
        let supportsProtocolLogout = (try? await acp.supportsLogout(spec: spec, cwd: NSHomeDirectory())) == true
        let methods = (try? await acp.authMethods(spec: spec, cwd: NSHomeDirectory())) ?? []
        let variableNames = storedACPAuthVariableNames(spec: spec, methods: methods)
        guard supportsProtocolLogout || !variableNames.isEmpty || isOpenCodeClient(spec) else {
            throw ACPError.protocolMismatch("This client does not support logout.")
        }
        var terminalOpened = false
        if supportsProtocolLogout {
            try await acp.signOut(spec: spec, cwd: NSHomeDirectory())
        } else if isOpenCodeClient(spec) {
            try await acp.openOpenCodeTerminalLogout(spec: spec)
            terminalOpened = true
        }
        guard let idx = acpClients.firstIndex(where: { $0.id == id }) else { return false }
        acpClients[idx].authMethodId = nil
        for name in variableNames {
            acpClients[idx].extraEnv[name] = nil
        }
        saveACPClients()
        return terminalOpened
    }

    private func isOpenCodeClient(_ spec: ACPClientSpec) -> Bool {
        if spec.registryId == "opencode" { return true }
        if case .binary(let path, _, _) = spec.launch {
            return URL(fileURLWithPath: path).lastPathComponent == "opencode"
        }
        return false
    }

    private func storedACPAuthVariableNames(spec: ACPClientSpec, methods: [ACPAuthMethod]) -> Set<String> {
        Set(methods.flatMap { method -> [String] in
            guard case .envVar(let variables, _) = method.kind else { return [] }
            return variables.map(\.name).filter { spec.extraEnv[$0] != nil }
        })
    }

    func isACPClientSignedIn(_ spec: ACPClientSpec) async -> Bool {
        if isOpenCodeClient(spec), await acp.hasOpenCodeCredentials() { return true }
        if spec.authMethodId != nil { return true }
        let launchEnv: [String: String]
        switch spec.launch {
        case .npx(_, _, let env), .uvx(_, _, let env), .binary(_, _, let env), .custom(_, _, let env):
            launchEnv = env
        }
        let configuredEnv = launchEnv.merging(spec.extraEnv) { _, override in override }
        guard !configuredEnv.isEmpty,
              let methods = try? await acp.authMethods(spec: spec, cwd: NSHomeDirectory())
        else { return false }
        return methods.contains { method in
            guard case .envVar(let vars, _) = method.kind else { return false }
            let present = vars.filter {
                !(configuredEnv[$0.name] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            return !present.isEmpty && vars.filter { !$0.optional }.allSatisfy { variable in
                present.contains { $0.name == variable.name }
            }
        }
    }

    /// Runs the agent-driven `authenticate` flow, remembers the method so
    /// turns can replay it, then re-probes models (sign-in often unlocks them).
    func authenticateACPClient(id: String, methodId: String) async throws {
        guard let spec = acpClients.first(where: { $0.id == id }) else { return }
        try await acp.authenticate(spec: spec, methodId: methodId, cwd: NSHomeDirectory())
        guard let idx = acpClients.firstIndex(where: { $0.id == id }) else { return }
        acpClients[idx].authMethodId = methodId
        saveACPClients()
        await refreshACPClientModels(id: id)
    }

    /// Stores credentials for an `env_var` auth method in the client's launch
    /// environment. Empty values remove the variable.
    func setACPClientCredentials(id: String, values: [String: String]) async {
        guard let idx = acpClients.firstIndex(where: { $0.id == id }) else { return }
        for (name, value) in values {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            acpClients[idx].extraEnv[name] = trimmed.isEmpty ? nil : trimmed
        }
        saveACPClients()
        await refreshACPClientModels(id: id)
    }

    func acpTerminalLogin(id: String, method: ACPAuthMethod) async throws -> InteractiveTerminalState {
        guard let spec = acpClients.first(where: { $0.id == id }),
              case .terminal(let command, let args, let env) = method.kind
        else { throw ACPError.protocolMismatch("Terminal sign-in is no longer available.") }
        return try await acp.terminalLogin(spec: spec, command: command, args: args, env: env)
    }

    func completeACPTerminalLogin(id: String, methodId: String?) async {
        // Console accounts live outside the legacy auth.json credential file.
        if let index = acpClients.firstIndex(where: { $0.id == id }),
           methodId == "rxcode-opencode-account" || ACPService.isCursorClient(acpClients[index]) {
            acpClients[index].authMethodId = methodId
            if methodId == "rxcode-opencode-account" {
                acpClients[index].extraEnv["OPENCODE_API_KEY"] = nil
            }
            saveACPClients()
        }
        await acp.retireSessions(clientId: id)
        await refreshACPClientModels(id: id)
    }

    /// Re-probes an installed client and persists the result. If the probe
    /// fails or the agent doesn't expose a model selector, the picker falls
    /// back to the built-in defaults for known registry agents.
    func refreshACPClientModels(id: String) async {
        guard let idx = acpClients.firstIndex(where: { $0.id == id }) else { return }
        let current = acpClients[idx]
        acpThinkingLevelsByClient[id] = nil
        let updated = await probedSpec(current, agentId: current.registryId ?? current.id)
        if let liveIdx = acpClients.firstIndex(where: { $0.id == id }) {
            acpClients[liveIdx] = updated
            if let persisted = updated.thinkingLevelsByModel, !persisted.isEmpty {
                acpThinkingLevelsByClient[id] = persisted
            }
            saveACPClients()
            scheduleMobileSnapshotBroadcast()
        }
    }

    func probedSpec(_ spec: ACPClientSpec, agentId: String) async -> ACPClientSpec {
        var result = spec
        let probeCwd = NSHomeDirectory()
        do {
            let catalog = try await acp.probeModelCatalog(spec: spec, cwd: probeCwd)
            result.thinkingLevelsByModel = catalog.thinkingLevelsByModel.isEmpty ? nil : catalog.thinkingLevelsByModel
            if let config = catalog.model {
                result.modelConfigId = config.configId
                result.models = config.options.map { $0.value }
                result.modelOptions = config.options
                logger.info("[ACP] probed \(result.models.count) models from \(agentId, privacy: .public) configId=\(config.configId, privacy: .public) current=\(config.currentValue ?? "nil", privacy: .public) models=[\(Self.acpModelListDescription(config.options), privacy: .public)]")
                return result
            }
            logger.info("[ACP] no model selector advertised by \(agentId, privacy: .public)")
            result.modelConfigId = nil
            result.models = []
            result.modelOptions = nil
            return result
        } catch {
            logger.warning("[ACP] model probe failed for \(agentId, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }

        // Probe missed — leave the model list empty. The picker injects a
        // synthetic "Default" entry so the client is still selectable; the
        // agent uses whatever model it chooses internally.
        result.modelConfigId = nil
        result.models = []
        result.modelOptions = nil
        result.thinkingLevelsByModel = nil
        return result
    }

    /// Writes a freshly-discovered model list back to the matching client
    /// spec. Called from the stream loop whenever `session/new` advertises
    /// a model selector — keeps the picker in sync with what the agent
    /// actually supports without requiring a settings round-trip.
    func applyDiscoveredACPModels(clientId: String, config: ACPModelConfig) {
        guard let idx = acpClients.firstIndex(where: { $0.id == clientId }) else { return }
        let newModels = config.options.map { $0.value }
        var updated = acpClients[idx]
        logger.info("[ACP] applying discovered models clientId=\(clientId, privacy: .public) configId=\(config.configId, privacy: .public) current=\(config.currentValue ?? "nil", privacy: .public) models=\(newModels.count) [\(Self.acpModelListDescription(config.options), privacy: .public)]")
        guard updated.models != newModels || updated.modelOptions != config.options || updated.modelConfigId != config.configId else {
            logger.info("[ACP] discovered models unchanged for clientId=\(clientId, privacy: .public)")
            return
        }
        updated.models = newModels
        updated.modelOptions = config.options
        updated.modelConfigId = config.configId
        if let existing = updated.thinkingLevelsByModel {
            let validKeys = Set(newModels).union([""])
            let filtered = existing.filter { validKeys.contains($0.key) }
            updated.thinkingLevelsByModel = filtered.isEmpty ? nil : filtered
        }
        acpClients[idx] = updated
        saveACPClients()
    }

    static func acpModelListDescription(_ options: [ACPModelOption]) -> String {
        options.map { option in
            option.name == option.value ? option.value : "\(option.value) (\(option.name))"
        }.joined(separator: ", ")
    }

    func resolveLaunch(
        for agent: ACPRegistryAgent, version: String,
        progress: (@Sendable (ACPInstallerService.Progress) -> Void)? = nil
    ) async throws -> ACPClientSpec.LaunchKind {
        guard ACPPackageVersion.isValid(version) else {
            throw ACPInstallError.invalidPackageVersion(package: agent.id, version: version)
        }
        if version != agent.version {
            if let npx = agent.distribution.npx {
                guard let package = ACPPackageVersion.npx(npx.package, version: version) else {
                    throw ACPInstallError.invalidPackageVersion(package: npx.package, version: version)
                }
                return .npx(package: package, args: npx.args ?? [], env: npx.env ?? [:])
            }
            if let uvx = agent.distribution.uvx {
                guard let package = ACPPackageVersion.uvx(uvx.package, version: version) else {
                    throw ACPInstallError.invalidPackageVersion(package: uvx.package, version: version)
                }
                return .uvx(package: package, args: uvx.args ?? [], env: uvx.env ?? [:])
            }
            throw ACPInstallError.historicalBinaryUnavailable(version: version)
        }
        // Prefer the platform binary; on download/extract failure, fall through.
        if let bin = agent.distribution.binary?[ACPPlatform.current] {
            do {
                let path = try await ACPInstallerService.shared.install(
                    bin, registryId: agent.id, version: agent.version, displayName: agent.name, progress: progress
                )
                return .binary(path: path, args: bin.args ?? [], env: bin.env ?? [:])
            } catch is CancellationError {
                // Cancelled from the Downloads window: don't fall back to npx/uvx.
                throw CancellationError()
            } catch {
                if let npx = agent.distribution.npx {
                    guard let package = ACPPackageVersion.npx(npx.package, version: agent.version) else {
                        throw ACPInstallError.invalidPackageVersion(package: npx.package, version: agent.version)
                    }
                    return .npx(package: package, args: npx.args ?? [], env: npx.env ?? [:])
                }
                if let uvx = agent.distribution.uvx {
                    guard let package = ACPPackageVersion.uvx(uvx.package, version: agent.version) else {
                        throw ACPInstallError.invalidPackageVersion(package: uvx.package, version: agent.version)
                    }
                    return .uvx(package: package, args: uvx.args ?? [], env: uvx.env ?? [:])
                }
                throw error
            }
        }
        if let npx = agent.distribution.npx {
            guard let package = ACPPackageVersion.npx(npx.package, version: agent.version) else {
                throw ACPInstallError.invalidPackageVersion(package: npx.package, version: agent.version)
            }
            return .npx(package: package, args: npx.args ?? [], env: npx.env ?? [:])
        }
        if let uvx = agent.distribution.uvx {
            guard let package = ACPPackageVersion.uvx(uvx.package, version: agent.version) else {
                throw ACPInstallError.invalidPackageVersion(package: uvx.package, version: agent.version)
            }
            return .uvx(package: package, args: uvx.args ?? [], env: uvx.env ?? [:])
        }
        throw ACPInstallError.noCompatibleDistribution
    }

    // MARK: - MCP Actions

    func refreshMCPServers() async {
        await managedMCPToolsDidChange()
        let revision = mcpStateRevision
        let mcp = mcp
        mcpIsLoading = true
        mcpListError = nil
        defer {
            if revision == mcpStateRevision {
                mcpIsLoading = false
            }
        }
        do {
            // Pass the active project so Settings can show global defaults plus
            // the effective per-project override state.
            let list = try await mcp.list(projectPath: activeProjectPath)
            // Preserve last-known status for rows that already exist so a list
            // refresh doesn't visually downgrade everything to .unknown.
            let merged = list.map { info in
                var row = info
                if let existing = mcpServers.first(where: { $0.id == info.id }) {
                    row.status = existing.status
                }
                return row
            }
            guard revision == mcpStateRevision else { return }
            mcpServers = merged
        } catch {
            guard revision == mcpStateRevision else { return }
            mcpListError = error.localizedDescription
            logger.error("MCP list failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func probeMCPServer(name: String) async {
        guard let info = mcpServers.first(where: { $0.name == name }) else {
            // Fall back to a name-only probe if the row hasn't loaded yet.
            let mcp = mcp
            let activeProjectPath = activeProjectPath
            await probeMCPServer(id: name, name: name, lookup: { await mcp.probe(name: name, projectPath: activeProjectPath) })
            return
        }
        await probeMCPServer(info: info)
    }

    /// Probe one specific row. Use this when the same server name appears in
    /// multiple scopes/projects (aggregated Settings list) so the right
    /// configuration is resolved.
    func probeMCPServer(info: MCPServerInfo) async {
        let mcp = mcp
        await probeMCPServer(id: info.id, name: info.name, lookup: { await mcp.probe(info: info) })
    }

    func probeMCPServer(id: String, name: String, lookup: @escaping () async -> MCPProbeResult) async {
        let revision = mcpStateRevision
        guard !mcpInFlightProbes.contains(id) else { return }
        mcpInFlightProbes.insert(id)
        defer {
            if revision == mcpStateRevision {
                mcpInFlightProbes.remove(id)
            }
        }

        let previousStatus: MCPStatus? = mcpServers.first(where: { $0.id == id })?.status
        let result = await lookup()
        guard revision == mcpStateRevision else { return }
        mcpProbeResults[id] = result

        let newStatus: MCPStatus = result.ok
            ? .connected
            : (result.requiresAuthentication ? .needsAuth : .failed(result.error ?? "Probe failed"))

        if let idx = mcpServers.firstIndex(where: { $0.id == id }) {
            mcpServers[idx].status = newStatus
        }

        // Disconnect notification: only fire on the connected→failed edge so we
        // don't spam the user on every failed re-probe.
        if case .connected = (previousStatus ?? .unknown),
           case .failed(let message) = newStatus
        {
            let serverName = name
            Task { @MainActor [weak self] in
                await self?.hookManager.dispatchMCPDisconnected(MCPDisconnectedPayload(name: serverName, error: message))
            }
        }
    }

    @discardableResult
    func addMCPServer(spec: MCPServerSpec, scope: MCPScope) async -> String? {
        do {
            try await mcp.add(spec: spec, scope: scope, projectPath: activeProjectPath)
            await refreshMCPServers()
            // Auto-probe on add so the new row shows live status and tool list
            // without the user clicking Test.
            await probeMCPServer(name: spec.name)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    @discardableResult
    func removeMCPServer(name: String, scope: MCPScope) async -> String? {
        do {
            try await mcp.remove(name: name, scope: scope)
            // Clear the probe entry that belonged to the removed row. The id
            // shape is `<scope>:[<projectPath>:]<name>` — drop any whose name
            // suffix and scope prefix match what we just removed.
            let scopePrefix = "\(scope.rawValue):"
            mcpProbeResults = mcpProbeResults.filter { key, _ in
                !(key.hasPrefix(scopePrefix) && key.hasSuffix(":\(name)"))
            }
            await refreshMCPServers()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    @discardableResult
    func setMCPServerGlobalEnabled(name: String, enabled: Bool) async -> String? {
        do {
            try await mcp.setGlobalEnabled(name: name, enabled: enabled)
            await refreshMCPServers()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    @discardableResult
    func setMCPServerProjectOverride(name: String, override: MCPProjectOverride) async -> String? {
        guard let activeProjectPath else {
            return "No active project selected."
        }
        do {
            try await mcp.setProjectOverride(name: name, projectPath: activeProjectPath, override: override)
            await refreshMCPServers()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Spawn the periodic MCP probe loop. Idempotent.
    func startMCPPeriodicProbe() {
        guard mcpPeriodicProbeTask == nil else { return }
        mcpPeriodicProbeTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: AppState.mcpPeriodicProbeInterval)
                guard !Task.isCancelled else { return }
                await self?.refreshAndProbeAllMCPServers()
            }
        }
    }

    /// Refresh the MCP server list and probe every server concurrently.
    /// Used at app launch (and on a 5-minute timer) so the Settings sheet shows
    /// live status without the user having to click "Test" on each row.
    func refreshAndProbeAllMCPServers() async {
        await refreshMCPServers()
        let snapshot = mcpServers
        guard !snapshot.isEmpty else { return }
        await withTaskGroup(of: Void.self) { group in
            for info in snapshot {
                group.addTask { [weak self] in
                    await self?.probeMCPServer(info: info)
                }
            }
        }
    }

}
