import Darwin
import Foundation
import os
import RxAgentClients
import RxCodeCore
import SwiftUI

extension AppState {

    // MARK: - Google Antigravity Identity & Migration

    static let antigravityCanonicalClientID = "antigravity"
    static let antigravitySetupSentinelID = "__antigravity_setup__"

    nonisolated static func isLegacyCatalogAntigravityClient(_ spec: ACPClientSpec) -> Bool {
        if spec.id.lowercased() == "antigravity-acp" { return true }
        if spec.registryId?.lowercased() == "antigravity-acp" { return true }
        switch spec.launch {
        case .binary(let path, _, _), .custom(let path, _, _):
            let name = URL(fileURLWithPath: path).lastPathComponent.lowercased()
            return ["agy_acp_server", "agy_acp_server.par", "antigravity-acp"].contains(name)
        default:
            return false
        }
    }

    nonisolated static func isAntigravityClient(_ spec: ACPClientSpec) -> Bool {
        if isLegacyCatalogAntigravityClient(spec) { return false }
        if spec.id == antigravityCanonicalClientID || spec.registryId?.lowercased() == "antigravity" {
            return true
        }
        switch spec.launch {
        case .binary(let path, _, _), .custom(let path, _, _):
            let name = URL(fileURLWithPath: path).lastPathComponent.lowercased()
            return name == "agy" || name == "antigravity"
        default:
            return false
        }
    }

    nonisolated static func isOfficialAntigravityClient(_ spec: ACPClientSpec) -> Bool {
        isAntigravityClient(spec)
    }

    var antigravityInstalled: Bool { antigravityInstallation != nil }
    var antigravitySignedIn: Bool { antigravityAccountStatus.isSignedInWithGoogle }
    var antigravityVersion: String? { antigravityInstallation?.version }
    var antigravityBinaryPath: String? { antigravityInstallation?.executablePath }

    /// Lightweight synthetic spec used only by `ACPUsageService` / CLI quota fetching.
    var antigravityUsageClientSpec: ACPClientSpec? {
        guard let installation = antigravityInstallation else { return nil }
        return ACPClientSpec(
            id: Self.antigravityCanonicalClientID,
            registryId: Self.antigravityCanonicalClientID,
            installedVersion: installation.version,
            displayName: "Google Antigravity",
            launch: .binary(path: installation.executablePath, args: installation.arguments, env: [:])
        )
    }

    /// True when Google Antigravity needs either installation or Google sign-in
    /// before a new thread can start cleanly.
    var antigravityNeedsSetup: Bool {
        !antigravityInstalled || !antigravitySignedIn
    }

    func isAntigravitySelection(
        model: String?,
        clientID: String? = nil,
        sessionIsAntigravity: Bool = false
    ) -> Bool {
        if let model, let parts = Self.splitACPModelKey(model) {
            let lower = parts.clientId.lowercased()
            if lower == Self.antigravityCanonicalClientID || lower == "antigravity-acp" {
                return true
            }
        }
        if let clientID, !clientID.isEmpty {
            let lower = clientID.lowercased()
            if lower == Self.antigravityCanonicalClientID || lower == "antigravity-acp" {
                return true
            }
        }
        return sessionIsAntigravity
    }

    var isSelectedProviderGoogleAntigravity: Bool {
        selectedAgentProvider == .antigravity
    }

    func googleAntigravityDefaultModel() -> String? {
        guard antigravityInstalled else { return nil }
        if let first = antigravityModels.first?.id, !first.isEmpty {
            return first
        }
        return antigravitySignedIn ? "gemini-4-neon" : nil
    }

    func googleAntigravityUsageSnapshot() -> UsagePluginSnapshot? {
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
        selectedAgentProvider = .antigravity
        if let model = googleAntigravityDefaultModel() {
            selectedModel = model
        }
    }

    func selectGoogleAntigravity(in window: WindowState) {
        guard !antigravityNeedsSetup else {
            window.showAntigravitySetup = true
            return
        }
        if let projectSelection = projectDefaultModelSelection(for: window.selectedProject),
           projectSelection.provider == .antigravity
        {
            setSessionModel(projectSelection.model, provider: .antigravity, in: window)
            return
        }
        if let model = googleAntigravityDefaultModel() {
            setSessionModel(model, provider: .antigravity, in: window)
            return
        }
        setSessionModel(Self.antigravitySetupSentinelID, provider: .antigravity, in: window)
    }

    // MARK: - Discovery, Migration & Account Status

    /// Migrates any persisted ACP-based Antigravity clients (`antigravity` or legacy
    /// `antigravity-acp`) out of `acpClients` so Google Antigravity runs directly via
    /// the native `agy` CLI (`AgentProvider.antigravity`).
    func pruneLegacyAntigravityCatalogClients() {
        let staleClients = acpClients.filter {
            Self.isLegacyCatalogAntigravityClient($0) || Self.isAntigravityClient($0)
        }
        let staleIDs = Set(staleClients.map(\.id)).union([Self.antigravityCanonicalClientID, "antigravity-acp"])

        for client in staleClients {
            Task { await acp.retireSessions(clientId: client.id) }
            removeACPClient(id: client.id, uninstallManagedBinary: Self.isLegacyCatalogAntigravityClient(client))
        }

        if selectedAgentProvider == .acp {
            let parts = Self.splitACPModelKey(selectedModel)
            if staleIDs.contains(selectedACPClientId)
                || (parts != nil && staleIDs.contains(parts!.clientId))
                || selectedModel == Self.antigravitySetupSentinelID
            {
                selectedAgentProvider = .antigravity
                selectedModel = AntigravityStreamParser.normalizedModelID(parts?.model ?? selectedModel)
                    ?? googleAntigravityDefaultModel()
                    ?? "gemini-4-neon"
            }
        }
    }

    func refreshAntigravityInstallation(removeMissingOfficialClients: Bool = false) async {
        pruneLegacyAntigravityCatalogClients()

        let environment = removeMissingOfficialClients ? await antigravity.resolvedEnvironment() : nil
        let official = await AntigravityRuntime.shared.discoverOfficialCLI(environment: environment)
        // Discovery probes the version asynchronously. The executable can be removed during that probe.
        if let official, !FileManager.default.isExecutableFile(atPath: official.executablePath) {
            return
        }
        antigravityOfficialInstallation = official
        antigravityInstallation = official

        reconcileACPUsageIntegrations()
        await refreshAntigravityAccountStatus()

        if antigravityInstalled && antigravitySignedIn {
            await refreshAntigravityModels()
        } else {
            antigravityModels = []
            antigravityLevelsByModel = [:]
        }
    }

    func refreshAntigravityModels() async {
        guard antigravityInstalled else {
            antigravityModels = []
            antigravityLevelsByModel = [:]
            return
        }
        do {
            let catalog = try await antigravity.fetchModelCatalog()
            if !catalog.models.isEmpty {
                antigravityModels = catalog.models
                antigravityLevelsByModel = catalog.reasoningLevelsByModel
                reasoningLevelsByProvider[.antigravity] = AntigravityService.defaultReasoningLevels
                scheduleMobileSnapshotBroadcast()
            }
        } catch {
            logger.warning("[Antigravity] model discovery failed: \(error.localizedDescription, privacy: .public)")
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
        sessionStates.values.contains { state in
            state.isStreaming && state.agentProvider == .antigravity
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

        let updated: AntigravityInstallation
        if let installDirectory {
            updated = try await AntigravityRuntime.shared.installOfficialCLI(targetDirectory: installDirectory, progress: progress)
        } else {
            updated = try await AntigravityRuntime.shared.updateOfficialCLI(executablePath: official.executablePath, progress: progress)
        }

        antigravityOfficialInstallation = updated
        antigravityInstallation = updated
        reconcileACPUsageIntegrations()
        scheduleMobileSnapshotBroadcast()

        Task { [weak self] in
            guard let self else { return }
            await refreshAntigravityAccountStatus()
            if antigravityInstallation == updated, antigravitySignedIn {
                await refreshAntigravityModels()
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

        guard !hasActiveAntigravityTurns() else {
            throw AntigravityRuntime.RuntimeError.commandFailed("Let active Antigravity CLI turns finish, then retry the uninstall.")
        }

        antigravityUninstallInProgress = true
        defer { antigravityUninstallInProgress = false }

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
        var env = await antigravity.resolvedEnvironment()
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
        await refreshAntigravityInstallation()
        guard antigravitySignedIn else { return false }

        if let window, let model = googleAntigravityDefaultModel() {
            setSessionModel(model, provider: .antigravity, in: window)
        }
        await refreshUsagePlugins()
        scheduleMobileSnapshotBroadcast()
        return true
    }

    func signOutAntigravity() async throws {
        await ACPUsageService.shared.invalidateAntigravitySession(clientID: Self.antigravityCanonicalClientID)

        if let official = antigravityOfficialInstallation {
            try await AntigravityRuntime.shared.signOut(for: official)
        } else {
            throw AntigravityRuntime.RuntimeError.unsupportedAction("Google Antigravity CLI is not installed.")
        }

        antigravityModels = []
        antigravityLevelsByModel = [:]
        await refreshAntigravityAccountStatus()
        await refreshUsagePlugins()
        scheduleMobileSnapshotBroadcast()
    }
}
