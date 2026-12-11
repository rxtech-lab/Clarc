import Darwin
import Foundation
import os
import RxAgentClients
import RxCodeCore
import SwiftUI

extension AppState {

    // MARK: - Google Antigravity Identity & Consolidation

    static let antigravityCanonicalClientID = "antigravity"
    static let antigravitySetupSentinelID = "__antigravity_setup__"

    nonisolated static func isAntigravityClient(_ spec: ACPClientSpec) -> Bool {
        if spec.id == antigravityCanonicalClientID { return true }
        if let registryId = spec.registryId?.lowercased(),
           registryId == "antigravity" || registryId == "antigravity-acp" {
            return true
        }
        switch spec.launch {
        case .binary(let path, _, _), .custom(let path, _, _):
            let name = URL(fileURLWithPath: path).lastPathComponent.lowercased()
            return ["agy", "agy_acp_server", "agy_acp_server.par", "antigravity", "antigravity-acp"].contains(name)
        default:
            return false
        }
    }

    nonisolated static func isOfficialAntigravityClient(_ spec: ACPClientSpec) -> Bool {
        if spec.id == antigravityCanonicalClientID || spec.registryId?.lowercased() == "antigravity" {
            return true
        }
        switch spec.launch {
        case .binary(let path, _, _), .custom(let path, _, _):
            return URL(fileURLWithPath: path).lastPathComponent.lowercased() == "agy"
        default:
            return false
        }
    }

    var antigravityInstalled: Bool { antigravityInstallation != nil }
    var antigravitySignedIn: Bool { antigravityAccountStatus.isSignedInWithGoogle }
    var antigravityVersion: String? { antigravityInstallation?.version }
    var antigravityBinaryPath: String? { antigravityInstallation?.executablePath }

    var officialAntigravityClient: ACPClientSpec? {
        acpClients.first { Self.isOfficialAntigravityClient($0) }
    }

    var catalogAntigravityClient: ACPClientSpec? {
        acpClients.first { Self.isAntigravityClient($0) && !Self.isOfficialAntigravityClient($0) }
    }

    /// The single consolidated Antigravity client used for New Thread and Settings.
    /// Prefers the official `agy acp` CLI when installed and enabled; otherwise falls
    /// back to an existing catalog `antigravity-acp` installation without modifying
    /// or deleting catalog specs used by older threads.
    var primaryAntigravityClient: ACPClientSpec? {
        if let official = officialAntigravityClient, official.enabled {
            return official
        }
        if let catalog = catalogAntigravityClient, catalog.enabled {
            return catalog
        }
        return officialAntigravityClient ?? catalogAntigravityClient
    }

    /// True when Google Antigravity needs either installation or Google sign-in
    /// before a new thread can start cleanly.
    var antigravityNeedsSetup: Bool {
        guard antigravityInstalled, let primary = primaryAntigravityClient, primary.enabled else {
            return true
        }
        return !antigravitySignedIn
    }

    func isAntigravitySelection(
        model: String?,
        clientID: String? = nil,
        sessionIsAntigravity: Bool = false
    ) -> Bool {
        let resolvedID: String? = {
            if let model, let parts = Self.splitACPModelKey(model), !parts.clientId.isEmpty {
                return parts.clientId
            }
            if let clientID, !clientID.isEmpty {
                return clientID
            }
            if let parts = acpSelectionParts(for: model), !parts.clientId.isEmpty {
                return parts.clientId
            }
            if !selectedACPClientId.isEmpty {
                return selectedACPClientId
            }
            return nil
        }()
        if let resolvedID {
            if let spec = acpClients.first(where: { $0.id == resolvedID }) {
                return Self.isAntigravityClient(spec)
            }
            let lower = resolvedID.lowercased()
            return lower == Self.antigravityCanonicalClientID || lower == "antigravity-acp"
        }
        return sessionIsAntigravity
    }

    var isSelectedProviderGoogleAntigravity: Bool {
        selectedAgentProvider == .acp && isAntigravitySelection(model: selectedModel, clientID: selectedACPClientId)
    }

    func googleAntigravityDefaultModel() -> String? {
        guard let client = primaryAntigravityClient, client.enabled else { return nil }
        if let sectionModel = availableAgentModelSections(includeFlowcy: false)
            .first(where: { $0.id == "acp:\(client.id)" || $0.id.hasPrefix("acp:\(client.id):group:") })?
            .models
            .first?
            .id
        {
            return sectionModel
        }
        if let first = client.models.first, !first.isEmpty {
            return "\(client.id)::\(first)"
        }
        return "\(client.id)::"
    }

    func googleAntigravityUsageSnapshot() -> UsagePluginSnapshot? {
        if let primary = primaryAntigravityClient,
           let snapshot = acpUsageSnapshot(for: nil, clientID: primary.id)
        {
            return snapshot
        }
        if let integration = usageDashboard.integrations.first(where: { $0.pluginID == ACPUsageProvider.antigravity.pluginID }),
           let snapshot = usageDashboard.snapshots.first(where: { $0.id == integration.id && $0.pluginID == integration.pluginID })
        {
            return snapshot
        }
        return nil
    }

    func googleAntigravityQuotaWindows() -> ACPQuotaWindowPair? {
        googleAntigravityUsageSnapshot()?.acpQuotaWindows()
    }

    func setDefaultGoogleAntigravity() {
        selectedAgentProvider = .acp
        selectedACPClientId = primaryAntigravityClient?.id ?? Self.antigravityCanonicalClientID
        if let model = googleAntigravityDefaultModel() {
            selectedModel = model
        }
    }

    func selectGoogleAntigravity(in window: WindowState) {
        if let projectSelection = projectDefaultModelSelection(for: window.selectedProject),
           projectSelection.provider == .acp,
           isAntigravitySelection(model: projectSelection.model)
        {
            setSessionModel(projectSelection.model, provider: .acp, in: window)
            return
        }
        if let model = googleAntigravityDefaultModel() {
            setSessionModel(model, provider: .acp, in: window)
            return
        }
        setSessionModel(Self.antigravitySetupSentinelID, provider: .acp, in: window)
    }

    // MARK: - Discovery & Account Status

    func refreshAntigravityInstallation(removeMissingOfficialClients: Bool = false) async {
        // Re-scan PATH after removal because the SDK may have cached the old binary path.
        let environment = removeMissingOfficialClients ? await acp.resolvedEnvironment() : nil
        let official = await AntigravityRuntime.shared.discoverOfficialCLI(environment: environment)
        // Discovery probes the version asynchronously. The executable can be removed during that probe.
        if let official, !FileManager.default.isExecutableFile(atPath: official.executablePath) {
            return
        }
        antigravityOfficialInstallation = official

        var catalogInstall: AntigravityInstallation?
        if let catalogSpec = catalogAntigravityClient {
            let path: String?
            let args: [String]
            switch catalogSpec.launch {
            case .binary(let p, let a, _), .custom(let p, let a, _):
                path = p
                args = a
            default:
                path = nil
                args = []
            }
            if let path {
                catalogInstall = AntigravityRuntime.shared.discoverCatalogBinary(
                    executablePath: path,
                    arguments: args,
                    knownVersion: catalogSpec.installedVersion
                )
            }
        }
        antigravityCatalogInstallation = catalogInstall
        antigravityInstallation = AntigravityRuntime.shared.preferredInstallation(
            official: official,
            catalog: catalogInstall
        )

        if let official {
            reconcileOfficialAntigravitySpec(with: official)
        } else if removeMissingOfficialClients {
            for client in acpClients.filter(Self.isOfficialAntigravityClient) {
                removeACPClient(id: client.id, uninstallManagedBinary: false)
            }
            reconcileACPUsageIntegrations()
        }

        await refreshAntigravityAccountStatus()

        // If signed in and the primary client has no discovered models yet, probe them
        // in the background so New Thread immediately shows reported models & thinking levels.
        if antigravitySignedIn, let primary = primaryAntigravityClient,
           primary.models.isEmpty, (primary.modelOptions ?? []).isEmpty {
            Task { [weak self] in
                await self?.refreshACPClientModels(id: primary.id)
                if let model = self?.primaryAntigravityClient?.models.first {
                    await self?.loadReasoningLevels(
                        for: .acp,
                        model: "\(primary.id)::\(model)",
                        cwd: NSHomeDirectory()
                    )
                }
            }
        }
    }

    /// Checks Google Antigravity sign-in state non-interactively (never opens a browser
    /// or starts a turn) and distinguishes Google OAuth from environment credentials.
    func refreshAntigravityAccountStatus() async {
        guard let installation = antigravityInstallation else {
            antigravityAccountStatus = AntigravityAccountStatus(state: .signedOut)
            return
        }
        let status = await AntigravityRuntime.shared.accountStatus(for: installation)
        guard antigravityInstallation == installation else { return }
        antigravityAccountStatus = status
    }

    private func reconcileOfficialAntigravitySpec(with installation: AntigravityInstallation) {
        let launch = ACPClientSpec.LaunchKind.binary(
            path: installation.executablePath,
            args: installation.arguments,
            env: [:]
        )
        let registryIcon = acpRegistry?.agents.first(where: { $0.id == "antigravity-acp" })?.icon
            ?? catalogAntigravityClient?.iconURL

        if let index = acpClients.firstIndex(where: { Self.isOfficialAntigravityClient($0) }) {
            var updated = acpClients[index]
            var changed = false
            if updated.launch != launch {
                updated.launch = launch
                changed = true
            }
            if let version = installation.version, updated.installedVersion != version {
                updated.installedVersion = version
                changed = true
            }
            if updated.iconURL == nil, let registryIcon {
                updated.iconURL = registryIcon
                changed = true
            }
            if changed {
                acpClients[index] = updated
                saveACPClients()
                reconcileACPUsageIntegrations()
            }
        } else {
            let spec = ACPClientSpec(
                id: Self.antigravityCanonicalClientID,
                registryId: Self.antigravityCanonicalClientID,
                installedVersion: installation.version,
                displayName: "Google Antigravity",
                launch: launch,
                iconURL: registryIcon
            )
            acpClients.append(spec)
            saveACPClients()
            reconcileACPUsageIntegrations()
        }
    }

    // MARK: - Install & Update (with Active-Turn Drain)

    func checkAntigravityLatestVersion(forceRefresh: Bool = false) async throws -> String {
        let manifest = try await AntigravityRuntime.shared.latestManifest(forceRefresh: forceRefresh)
        antigravityLatestVersion = manifest.version
        return manifest.version
    }

    func installAntigravityOfficialCLI(
        progress: (@Sendable (AntigravityProgress) -> Void)? = nil
    ) async throws -> AntigravityInstallation {
        try ensureAntigravityRuntimeIdle()
        antigravityUpdateInProgress = true
        defer { antigravityUpdateInProgress = false }
        let installed = try await AntigravityRuntime.shared.installOfficialCLI(progress: progress)
        await refreshAntigravityInstallation()
        scheduleMobileSnapshotBroadcast()
        return installed
    }

    func hasActiveAntigravityTurns() -> Bool {
        hasActiveAntigravityTurns(clientIDs: Set(acpClients.filter(Self.isAntigravityClient).map(\.id)))
    }

    private func hasActiveAntigravityTurns(clientIDs antigravityClientIDs: Set<String>) -> Bool {
        guard !antigravityClientIDs.isEmpty else { return false }
        return sessionStates.values.contains { state in
            state.isStreaming && state.agentProvider == .acp && {
                if let cid = state.acpClientId, antigravityClientIDs.contains(cid) { return true }
                if let parts = acpSelectionParts(for: state.model), antigravityClientIDs.contains(parts.clientId) {
                    return true
                }
                return false
            }()
        }
    }

    /// Waits for active Antigravity turns to finish before replacing or restarting
    /// the Antigravity runtime binary. Returns false if turns are still active at timeout.
    func drainActiveAntigravityTurns(timeoutSeconds: Double = 60) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while hasActiveAntigravityTurns() {
            guard Date() < deadline, !Task.isCancelled else { return false }
            try? await Task.sleep(for: .milliseconds(250))
        }
        return true
    }

    func updateAntigravityOfficialCLI(
        progress: (@Sendable (AntigravityProgress) -> Void)? = nil
    ) async throws -> AntigravityInstallation? {
        try ensureAntigravityRuntimeIdle()
        guard let official = antigravityOfficialInstallation else {
            return try await installAntigravityOfficialCLI(progress: progress)
        }
        antigravityUpdateInProgress = true
        defer { antigravityUpdateInProgress = false }

        let attributes = try FileManager.default.attributesOfItem(atPath: official.executablePath)
        // The manifest installer owns regular binaries at these locations. Follow the native
        // update path for external installations, including package-manager symlinks.
        let installDirectory = attributes[.type] as? FileAttributeType == .typeRegular
            ? antigravityCLIInstallDirectory(for: official.executablePath) : nil
        if installDirectory != nil {
            guard FileManager.default.isExecutableFile(atPath: official.executablePath) else {
                throw AntigravityRuntime.RuntimeError.executableMissing(official.executablePath)
            }
            progress?(AntigravityProgress(phase: .resolving, message: "Checking latest Antigravity CLI release…"))
            let latest = try await checkAntigravityLatestVersion(forceRefresh: true)
            if Self.isAntigravityCLIUpToDate(installed: official.version, latest: latest) {
                return nil
            }
        }

        if hasActiveAntigravityTurns() {
            progress?(AntigravityProgress(
                phase: .resolving,
                message: "Waiting for active Antigravity turns to finish before updating…"
            ))
            let drained = await drainActiveAntigravityTurns()
            guard drained else {
                throw AntigravityRuntime.RuntimeError.commandFailed(
                    "Active Antigravity turns are still running. Stop or let them finish, then retry the update."
                )
            }
        }

        // Retire idle pooled Antigravity processes so the updated binary starts fresh.
        for client in acpClients where Self.isOfficialAntigravityClient(client) {
            await acp.retireSessions(clientId: client.id)
        }

        let updated: AntigravityInstallation
        if let installDirectory {
            updated = try await AntigravityRuntime.shared.installOfficialCLI(targetDirectory: installDirectory, progress: progress)
        } else {
            updated = try await AntigravityRuntime.shared.updateOfficialCLI(executablePath: official.executablePath, progress: progress)
        }

        antigravityOfficialInstallation = updated
        antigravityInstallation = updated
        reconcileOfficialAntigravitySpec(with: updated)
        scheduleMobileSnapshotBroadcast()

        Task { [weak self] in
            guard let self else { return }
            await refreshAntigravityAccountStatus()
            if antigravityInstallation == updated, antigravitySignedIn, let primary = primaryAntigravityClient {
                await refreshACPClientModels(id: primary.id)
            }
        }
        return updated
    }

    nonisolated static func isAntigravityCLIUpToDate(installed: String?, latest: String) -> Bool {
        AgentRuntimeVersion.parse(installed) != nil
            && AgentRuntimeVersion.parse(latest) == latest
            && !latest.components(separatedBy: "+")[0].contains("-")
            && !AgentRuntimeVersion.isUpdate(latest, for: installed)
    }

    // MARK: - Uninstall

    var uninstallableAntigravityCLIPath: String? {
        guard let path = antigravityOfficialInstallation?.executablePath,
              antigravityCLIInstallDirectory(for: path) != nil else { return nil }
        return path
    }

    private func antigravityCLIInstallDirectory(for path: String) -> URL? {
        let executable = URL(fileURLWithPath: path).standardizedFileURL
        let supportedDirectories = [AntigravityRuntime.defaultInstallDirectory, AntigravityRuntime.managedInstallDirectory]
        return supportedDirectories.first { $0.appendingPathComponent("agy").standardizedFileURL == executable }
    }

    func uninstallAntigravityOfficialCLI(at path: String) async throws {
        try ensureAntigravityRuntimeIdle()
        guard uninstallableAntigravityCLIPath == path else {
            throw AntigravityRuntime.RuntimeError.unsupportedAction("Refresh Agent settings and select the Antigravity CLI installation again.")
        }

        let clients = acpClients.filter(Self.isOfficialAntigravityClient)
        guard !hasActiveAntigravityTurns(clientIDs: Set(clients.map(\.id))) else {
            throw AntigravityRuntime.RuntimeError.commandFailed("Let active Antigravity CLI turns finish, then retry the uninstall.")
        }

        antigravityUninstallInProgress = true
        defer { antigravityUninstallInProgress = false }

        for client in clients {
            await acp.retireSessions(clientId: client.id)
        }
        try await Task.detached { try Self.removeAntigravityExecutable(at: path) }.value

        await refreshAntigravityInstallation(removeMissingOfficialClients: true)
        scheduleMobileSnapshotBroadcast()
        Task { await refreshUsagePlugins() }
    }

    nonisolated static func removeAntigravityExecutable(at path: String) throws {
        let files = FileManager.default
        do {
            let attributes = try files.attributesOfItem(atPath: path)
            guard attributes[.type] as? FileAttributeType == .typeRegular else {
                throw AntigravityRuntime.RuntimeError.unsupportedAction("Use the original installation method to remove Antigravity CLI at \(path).")
            }
        } catch let error as NSError where error.domain == NSCocoaErrorDomain
            && (error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError) {
            // A concurrent external uninstall already removed this executable.
            return
        }
        if unlink(path) != 0, errno != ENOENT {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: path])
        }
    }

    private func ensureAntigravityRuntimeIdle() throws {
        guard !antigravityUninstallInProgress else {
            throw AntigravityRuntime.RuntimeError.commandFailed("Wait for the Antigravity CLI uninstall to finish.")
        }
        guard !antigravityUpdateInProgress else {
            throw AntigravityRuntime.RuntimeError.commandFailed("Wait for the Antigravity installation or update to finish, then retry.")
        }
    }

    // MARK: - Sign In & Sign Out

    func antigravityTerminalSignInState(noBrowser: Bool = false) async throws -> InteractiveTerminalState {
        guard let installation = antigravityOfficialInstallation ?? antigravityInstallation,
              let argv = AntigravityRuntime.shared.signInCommand(for: installation, noBrowser: noBrowser),
              let executable = argv.first
        else {
            throw AntigravityRuntime.RuntimeError.unsupportedAction(
                "Official Antigravity CLI is not installed."
            )
        }
        var env = await acp.resolvedEnvironment()
        env = ACPService.interactiveAuthEnvironment(env)
        return InteractiveTerminalState(
            title: "Sign In to Google Antigravity",
            executable: executable,
            arguments: Array(argv.dropFirst()),
            environment: env.map { "\($0.key)=\($0.value)" },
            currentDirectory: NSHomeDirectory(),
            reportToChat: false
        )
    }

    /// Re-verifies account status after sign-in, refreshes models & thinking levels,
    /// and optionally selects Google Antigravity in the active New Thread window.
    @discardableResult
    func completeAntigravitySignIn(in window: WindowState? = nil) async -> Bool {
        for client in acpClients where Self.isAntigravityClient(client) {
            await acp.retireSessions(clientId: client.id)
        }
        await refreshAntigravityInstallation()
        guard antigravitySignedIn else { return false }

        if let primary = primaryAntigravityClient {
            if let index = acpClients.firstIndex(where: { $0.id == primary.id }) {
                acpClients[index].authMethodId = "oauth-personal"
                saveACPClients()
            }
            await refreshACPClientModels(id: primary.id)
            if let refreshed = acpClients.first(where: { $0.id == primary.id }) {
                let firstModel = refreshed.modelOptions?.first?.value ?? refreshed.models.first ?? ""
                let composite = "\(refreshed.id)::\(firstModel)"
                await loadReasoningLevels(
                    for: .acp,
                    model: composite,
                    cwd: window?.selectedProject?.path ?? NSHomeDirectory()
                )
                if let window {
                    setSessionModel(composite, provider: .acp, in: window)
                }
            }
        }
        await refreshUsagePlugins()
        scheduleMobileSnapshotBroadcast()
        return true
    }

    func signOutAntigravity() async throws {
        let antigravityClients = acpClients.filter { Self.isAntigravityClient($0) }
        for client in antigravityClients {
            await acp.retireSessions(clientId: client.id)
            await ACPUsageService.shared.invalidateAntigravitySession(clientID: client.id)
        }

        if let official = antigravityOfficialInstallation {
            try await AntigravityRuntime.shared.signOut(for: official)
        } else if let catalog = catalogAntigravityClient {
            try await acp.signOut(spec: catalog, cwd: NSHomeDirectory())
        } else {
            throw AntigravityRuntime.RuntimeError.unsupportedAction("Google Antigravity is not installed.")
        }

        for idx in acpClients.indices where Self.isAntigravityClient(acpClients[idx]) {
            acpClients[idx].authMethodId = nil
            acpClients[idx].thinkingLevelsByModel = nil
            acpThinkingLevelsByClient[acpClients[idx].id] = nil
        }
        saveACPClients()
        await refreshAntigravityAccountStatus()
        await refreshUsagePlugins()
        scheduleMobileSnapshotBroadcast()
    }
}
