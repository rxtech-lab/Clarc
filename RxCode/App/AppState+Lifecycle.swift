import Foundation
import struct RxAgentSDK.ClaudeCodeClient
import os
import RxAuthSwift
import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI

struct ThreadFileEditsLoadID: Hashable {
    let sessionId: String
    let revision: Int
}

extension AppState {
    // MARK: - Private State

    // MARK: - Initialization

    /// Convenience init that creates a fresh, unshared `AppCore`. Used by the
    /// menu-bar / tests / any call site that doesn't yet thread a shared core.
    convenience init(
        persistence injectedPersistence: (any AppStatePersistenceService)? = nil,
        startBackgroundServices: Bool = true
    ) {
        self.init(
            core: AppCore(),
            persistence: injectedPersistence,
            startBackgroundServices: startBackgroundServices
        )
    }

    func observePermissionRequests() -> Task<Void, Never> {
        Task { [weak self, permission] in
            for await change in await permission.subscribeToChanges() {
                guard let self else { break }
                switch change {
                case .queued(let request): queuePermissionRequest(request)
                case .withdrawn(let request): clearResolvedPermissionRequests([request])
                }
            }
        }
    }

    func configureRuntimeServices(startBackgroundServices: Bool) {
        self.runService.onTasksChanged = { [weak self] in
            Task { @MainActor [weak self] in
                self?.broadcastMobileRunTasks()
            }
        }

        installSDKBackendsIfEnabled()

        if startBackgroundServices && !AppSupport.isUnitTesting {
            // Bridge ACP `session/request_permission` and Codex in-band permission
            // requests into the existing PermissionServer.
            let permission = self.permission
            let codex = self.codex
            let claude = self.claude
            let ideMCPServer = self.ideMCPServer
            let autoReview = PermissionAutoReviewService(store: localModels)
            Task { [acp] in
                await acp.setPermissionServer(permission)
                await acp.setAutoReview { request in await autoReview.review(request) }
                await codex.setPermissionServer(permission)
                await claude.setPermissionServer(permission)
                await ideMCPServer.setHandler(self)
            }

            // Boot the on-device thread search index in the background. The actor
            // loads cached chunks on `start`, then kicks off a one-time backfill
            // of any threads that don't have chunks yet.
            let searchService = self.searchService
            let memoryService = self.memoryService
            let keepsGlobalRows = self.activeWorkspace.isPersonal
            let threadStore = self.threadStore
            let threadStoreReader = self.threadStoreReader
            let persistence = self.persistence
            let workspaceDefaults = self.workspaceDefaults
            Task.detached(priority: .utility) { [weak self] in
                await searchService.setWorkspaceDefaults(workspaceDefaults)
                await searchService.start(threadStore: threadStore, reader: threadStoreReader)
                await memoryService.start(threadStore: threadStore, keepsGlobalRows: keepsGlobalRows)
                await searchService.backfillIfNeeded(
                    loadAll: { await threadStoreReader.loadSummaries() },
                    loadFull: { @MainActor [weak self] summary -> ChatSession? in
                        let cwd = self?.projects.first(where: { $0.id == summary.projectId })?.path ?? ""
                        return await persistence.loadFullSession(summary: summary, cwd: cwd)
                    }
                )
            }
        }
        // Mobile sync is owned by a single (frontmost) workspace — bound by
        // WorkspaceManager, not here, so multiple workspace windows don't all
        // respond to the same mobile request.

        // Build the hook controller/manager last — the controller captures
        // `self` (weakly) and every other service it forwards to is now ready.
        let hookController = AppStateHookController(app: self)
        self.hookController = hookController
        self.hookManager = HookManager(controller: hookController)
        self.reviewScheduler = ReviewScheduler(app: self)
        registerBuiltInHooks()
        registerBuiltInAgentHooks()
    }

    /// Once per app launch — start services and load shared data.
    ///
    /// Only the data the first frame renders is awaited here; everything else
    /// (agent discovery, sign-in restore, registries, store maintenance) runs
    /// alongside or after it. Launch previously sat on the splash screen
    /// through a `/bin/zsh -ilc` PATH probe, two CLI version checks, a Codex
    /// model round trip and a network token refresh before it began reading
    /// the sidebar's own data.
    func initialize() async {
        if let workspaceInitializationTask {
            await workspaceInitializationTask.value
            return
        }
        guard !isInitialized else { return }
        let task = Task { await loadWorkspace() }
        workspaceInitializationTask = task
        await task.value
        workspaceInitializationTask = nil
    }

    private func loadWorkspace() async {
        #if DEBUG
        if AppSupport.isScreenshotCapture {
            await initializeScreenshotWorkspace()
            return
        }
        #endif
        let launchStart = ContinuousClock.now
        async let cachedBranchStatus = CacheStorageService.shared.loadBranchStatus(workspaceID: activeWorkspace.id)

        ThemeStore.shared.current = selectedTheme
        // Settings forms in progress didn't survive the last quit.
        StudioModelConfig.clearPending()
        localModels.onModelInstalled = { [weak self] model in
            self?.generateStudioConfigAfterDownload(model)
        }
        ThemeStore.shared.fontSizeAdjustment = fontSizeAdjustment
        ThemeStore.shared.messageFontSizeAdjustment = messageFontSizeAdjustment

        // Services nothing on the critical path waits for, started first so
        // they overlap the loads below.
        if !AppSupport.isUnitTesting {
            startEagerBackgroundServices()
        }

        await persistence.migrateSessionsToGlobalStorage()
        #if DEBUG
        if ReminderRecording.enabled {
            do {
                try await prepareReminderRecording()
            } catch {
                let alert = NSAlert(error: error)
                alert.messageText = "Could not open the reminder recording workspace"
                alert.runModal()
                return
            }
        }
        do { try await seedDesignStudioUITestIfRequested() }
        catch { logger.error("Cannot load the Design Studio test fixture: \(error.localizedDescription)") }
        let testEnvironment = ProcessInfo.processInfo.environment
        if AppSupport.isUnitTesting, testEnvironment["RXCODE_UI_TESTING"] == "1",
           let json = testEnvironment["RXCODE_UI_TEST_COMPOSER_CATALOG"],
           let catalog = CodexAppServer.decodeJSONValue(json) {
            await loadACPClientsFromDisk()
            let entries = CodexAppServer.reasoningLevels(fromCatalog: catalog)
            codexLevelsByModel = Dictionary(uniqueKeysWithValues: entries)
            reasoningLevelsByProvider[.codex] = entries.flatMap { $0.1 }
            fastModeDefaults[.codex] = CodexAppServer.fastModeDefaults(fromCatalog: catalog)
            codexModels = entries.map { AgentModel(provider: .codex, id: $0.0, displayName: Self.modelDisplayName($0.0, provider: .codex)) }
        }
        if AppSupport.isUnitTesting, testEnvironment["RXCODE_UI_TESTING"] == "1",
           testEnvironment["RXCODE_UI_TEST_AGENTS_HISTORY"] == "1" {
            do { try await seedAgentsHistoryUITest() }
            catch { logger.error("Cannot load the Agents history test fixture: \(error.localizedDescription)") }
        }
        if AppSupport.isUnitTesting, testEnvironment["RXCODE_UI_TESTING"] == "1",
           testEnvironment["RXCODE_UI_TEST_AGENT_CHAT"] == "1" {
            for summary in await persistence.loadAllLegacySessionSummaries() { threadStore.upsert(summary) }
            await loadAgentHubFromDisk()
        }
        if AppSupport.isUnitTesting, ProcessInfo.processInfo.environment["RXCODE_UI_TESTING"] == "1",
           let title = ProcessInfo.processInfo.environment["RXCODE_UI_TEST_SAVED_THREAD"] {
            let session = ChatSession(id: UUID().uuidString, projectId: Project.globalChatID, title: title,
                                      messages: [ChatMessage(role: .user, content: "Saved conversation")], origin: .legacyRxCode)
            try? await persistence.saveSession(session)
            threadStore.upsert(session.summary)
        }
        #endif
        projects = await loadDeduplicatedProjects()
        seedUITestBriefingIfRequested()

        // Task boards back the landing surface, so they load with the project
        // list. Decoding happens inside the persistence actor.
        await loadAllTaskBoards()

        // Sidebar threads are sourced from the local SwiftData store. The CLI
        // is still the transcript backend (replay on thread open), but it does
        // not drive thread discovery.
        //
        // Every index the sidebar reads — summaries, review verdicts, the
        // file-edit and todo indexes, queued drafts — is fetched in a single
        // pass on a background context, so a store with thousands of rows no
        // longer blocks the main thread while the window comes up.
        let (snapshot, savedStatus) = await (threadStoreReader.loadStartupSnapshot(), cachedBranchStatus)
        allSessionSummaries = snapshot.summaries
        reviewPassedBySession = snapshot.reviewVerdicts
        threadFileEditPresence = snapshot.fileEditPresence
        todoProgressBySession = snapshot.todoProgress
        persistedQueues = snapshot.queues
        if !isInitialized {
            ciBranchesBySessionId = snapshot.branches
            restoreBranchStatus(savedStatus)
        }

        permissionMode = Self.storedPermissionMode(workspaceDefaults)

        scheduleBriefingPlansRefresh()
        isInitialized = true
        if !AppSupport.isTestProcess { startCIStatusPoller() }
        scheduleDesktopWidgetUpdate()
        resumeReadyTaskDependencies()

        let elapsed = ContinuousClock.now - launchStart
        let elapsedMs = Double(elapsed.components.seconds) * 1_000
            + Double(elapsed.components.attoseconds) / 1_000_000_000_000_000
        logger.info("Launch critical path took \(String(format: "%.0f", elapsedMs))ms (threads=\(self.allSessionSummaries.count) projects=\(self.projects.count))")

        // Hand the rest of the boot to a task so the window can finish coming
        // up (per-window init runs right after this returns).
        if !AppSupport.isUnitTesting {
            Task { [weak self] in await self?.finishInitialization() }
        }
    }

    /// Work that has to start as early as possible but that the first frame
    /// does not read: the permission server, agent discovery, and sign-in.
    private func startEagerBackgroundServices() {
        // Prewarm each backend's shell PATH cache in parallel so the first
        // user message in a thread doesn't pay the `/bin/zsh -ilc` round trip
        // on its critical path. All three share `ShellPathResolver`, so this is
        // one shell spawn — and none at all once a previous launch has
        // remembered the PATH.
        Task { [claude, codex, acp] in
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await claude.prewarm() }
                group.addTask { await codex.prewarm() }
                group.addTask { await acp.prewarm() }
            }
        }

        // CLI discovery spawns `claude --version`, `codex --version` and a
        // Codex `model/list` round trip. Settings and the model picker read the
        // results; nothing on the launch path does.
        Task { [weak self] in await self?.refreshAgentInstallations() }

        Task { [weak self] in
            guard let self else { return }
            do {
                try await permission.start()
            } catch {
                logger.error("Failed to start permission server: \(error.localizedDescription)")
            }
        }

        // React to RxAuthSwift session expiry by clearing autopilot repos.
        // `isSignedIn`/`rxUser` are computed from the manager, so they update
        // automatically when `OAuthManager` flips to `.unauthenticated`.
        NotificationCenter.default.addObserver(
            forName: .rxAuthSessionExpired,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, rxAuth.manager.authState == .unauthenticated else { return }
                repos = []
                await clearCIStatus()
            }
        }

        if !AppSupport.isTestProcess {
            Task { [weak self] in
                guard let self else { return }
                // Restore an existing rxauth session (token refresh runs silently).
                // One-time migration: purge the legacy GitHub device-flow access
                // token from the old `com.claudework.github` keychain entry so it
                // never gets re-used. Runs off the main actor and only until it
                // succeeds (a missing entry counts): a `SecItem` call can block for
                // seconds on a keychain permission prompt, which froze launch.
                let legacyTokenPurgedKey = "didPurgeLegacyGitHubAccessToken"
                if !UserDefaults.standard.bool(forKey: legacyTokenPurgedKey) {
                    Task.detached(priority: .utility) {
                        if (try? KeychainHelper.delete(service: "com.claudework.github", account: "access_token")) != nil {
                            UserDefaults.standard.set(true, forKey: legacyTokenPurgedKey)
                        }
                    }
                }
                // `OAuthManager.checkExistingAuth` refreshes the access token if it
                // has expired and starts its own 5-minute refresh timer, so no
                // extra scheduling is needed here.
                await rxAuth.restore()
                if isSignedIn {
                    startAutopilotWarmup()
                    startCIStatusPoller()
                } else {
                    await clearCIStatus()
                }
                // Keeps cloud projects' task boards in sync with Autopilot
                // (no-ops until signed in).
                startCloudProjectSync()
            }
        }
    }

    /// Everything that can wait until the window is on screen: registries,
    /// retention policy, and the store sweeps that keep orphan rows out of
    /// history and search.
    private func finishInitialization() async {
        marketplaceCustomSources = await marketplace.customSources()

        // Hydrate ACP state (clients + cached registry) so the model picker and
        // Settings tab don't flash empty on first open.
        await loadACPClientsFromDisk()
        await loadAgentHubFromDisk()
        await loadScheduledTasksFromDisk()
        // Before the timer, which would otherwise deliver checks of unsettled work.
        await recoverAssignments()
        startGroupMonitor()
        await recoverAgentMessages()
        startScheduledTaskTimer()
        await loadBriefingNotificationSettings()
        if ExtensionPluginAPI.v2Enabled {
            let catalog = ExtensionCatalogController.shared
            catalog.appState = self
            #if RXCODE_EXTENSION_RELEASE_GATE && !DEBUG
            // The notarized discovery candidate seeds through the same installer as a bundled provider.
            let root = AppSupport.bundleScopedURL.appending(path: "DiscoveryProbeWorkspace")
            do {
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                try await catalog.seedUsage("discovery-probe", workspace: root)
            } catch {
                logger.error("Could not seed the discovery probe: \(error.localizedDescription, privacy: .public)")
            }
            #endif
        }
        await startUsagePlugins()
        Task { [weak self] in await self?.refreshACPRegistry(forceRefresh: false) }

        await runStartupStoreMaintenance()

        // Warm MCP server statuses in the background so the Settings sheet
        // shows live connection results without the user clicking "Test".
        Task { [weak self] in
            await self?.refreshAndProbeAllMCPServers()
        }

        // Warm the rate-limit usage so the menu-bar label has data before the
        // popover is opened.
        Task { [weak self] in
            await self?.refreshRateLimitUsage()
            await self?.refreshCodexRateLimitUsage()
        }
        startRateLimitSampling()

        // Recurring probe so disconnected MCP servers surface promptly even
        // when the user isn't actively interacting with the Settings tab.
        startMCPPeriodicProbe()
    }

    /// Launch-time store sweeps: project briefing metadata, then the
    /// archive/delete retention policy. These write, so they run on the main
    /// store rather than the background reader's context.
    func runStartupStoreMaintenance() async {
        let knownProjectIds = Set(sessionProjects.map(\.id))

        let prunedBriefingMetadata = threadStore.deleteBriefingMetadata(
            excludingProjectIds: knownProjectIds
        )
        if prunedBriefingMetadata.threadSummaries > 0 || prunedBriefingMetadata.branchBriefings > 0 {
            threadSummaryRevision &+= 1
            branchBriefingRevision &+= 1
            logger.info("Pruned orphan briefing metadata summaries=\(prunedBriefingMetadata.threadSummaries) briefings=\(prunedBriefingMetadata.branchBriefings)")
        }

        // Chats and their search entries are global and outlive their projects.

        autoArchiveExpiredSessionsIfNeeded()
        await autoDeleteExpiredSessionsIfNeeded()
        purgeStaleBranchBriefingsIfNeeded()
    }

    /// Share discovery with a composer opened before startup has finished.
    func loadClaudeCatalog() async {
        if let claudeCatalogTask {
            await claudeCatalogTask.value
            return
        }
        let task = Task { await self.discoverClaudeCatalog() }
        claudeCatalogTask = task
        await task.value
        claudeCatalogTask = nil
    }

    private func discoverClaudeCatalog() async {
        let claudeBinary = await claude.findClaudeBinary()
        claudeBinaryPath = claudeBinary
        claudeInstalled = claudeBinary != nil
        if let claudeBinary {
            let catalog = await claude.modelCatalog(binary: claudeBinary)
            claudeEffortsByModel = catalog?.efforts ?? [:]
            // The optional SDK backend owns its own settings and cannot apply this CLI override.
            fastModeDefaults[.claudeCode] = agentBackendOverrides[.claudeCode] == nil ? catalog?.fastModeDefaults : nil
            claudeModels = catalog?.models ?? ClaudeCodeClient(binaryPath: claudeBinary).fallbackModels.map {
                AgentModel(provider: .claudeCode, id: $0.id, displayName: $0.displayName,
                           description: $0.modelDescription ?? "")
            }
        } else {
            claudeModels = []
            claudeEffortsByModel = [:]
            fastModeDefaults[.claudeCode] = nil
        }
    }

    func refreshAgentInstallations() async {
        await loadClaudeCatalog()
        for provider in [AgentProvider.claudeCode, .codex] {
            reasoningLevelsByProvider.removeValue(forKey: provider)
            await loadReasoningLevels(for: provider)
        }

        claudeVersion = nil
        if claudeInstalled {
            do {
                claudeVersion = try await claude.checkVersion()
            } catch {
                logger.warning("Failed to fetch Claude CLI version: \(error.localizedDescription)")
            }
        }

        let codexBinary = await codex.findCodexBinary()
        codexBinaryPath = codexBinary
        codexInstalled = codexBinary != nil
        codexVersion = nil

        if codexBinary != nil {
            do {
                codexVersion = try await codex.checkVersion()
                codexModels = await codex.fetchModels()
                logger.info("Codex CLI detected; fetched \(self.codexModels.count) Codex models")
                if codexModels.isEmpty {
                    logger.warning("Codex model discovery returned empty; using built-in Codex fallback models")
                }
                Task { [weak self] in
                    await self?.refreshCodexRateLimitUsage()
                }
            } catch {
                logger.warning("Failed to fetch Codex CLI version or models: \(error.localizedDescription)")
            }
        } else {
            codexModels = []
            logger.info("Codex CLI not detected; Codex model list cleared")
        }

        await refreshAntigravityInstallation()
        await refreshAgentSignInStatus()
    }

    /// Re-read each CLI's stored credentials so settings can offer
    /// "Re-sign In" instead of "Sign In" when an account is already linked.
    func refreshAgentSignInStatus() async {
        let claude = claude, codex = codex
        let checkClaude = claudeInstalled, checkCodex = codexInstalled
        async let claudeSignedIn = checkClaude ? claude.isSignedIn() : false
        async let codexSignedIn = checkCodex ? codex.isSignedIn() : false
        self.claudeSignedIn = await claudeSignedIn
        self.codexSignedIn = await codexSignedIn
        await refreshAntigravityAccountStatus()
    }

    func refreshOpenAISummarizationModels() async {
        let endpoint = openAISummarizationEndpoint
        let apiKey = openAISummarizationAPIKey

        isLoadingOpenAISummarizationModels = true
        openAISummarizationModelsError = nil
        defer { isLoadingOpenAISummarizationModels = false }

        do {
            let models = try await openAISummarization.fetchModels(endpoint: endpoint, apiKey: apiKey)
            openAISummarizationModels = models
            if openAISummarizationModel.isEmpty || !models.contains(openAISummarizationModel) {
                openAISummarizationModel = models.first ?? ""
            }
        } catch {
            openAISummarizationModelsError = error.localizedDescription
            logger.warning("Failed to fetch OpenAI summarization models: \(error.localizedDescription)")
        }
    }

    /// Per-window initialization — restore selected project and load session history
    func initializeWindow(_ window: WindowState, selectingProjectId: UUID? = nil) async {
        guard !window.isInitialized else { return }
        let inspectorKey = selectingProjectId.map { "\(AppStorageKeys.rightInspectorLayout).project.\($0.uuidString)" }
            ?? AppStorageKeys.rightInspectorLayout
        window.restoreInspectorLayout(forKey: workspaceDefaults.key(inspectorKey))

        // Install the review-countdown handler. The Stop / Start-now buttons on
        // the countdown card route through here to the review scheduler.
        window.reviewCountdownHandler = { [weak self] parentSessionKey, action in
            guard let self else { return }
            switch action {
            case .startNow: self.reviewScheduler.startNow(parentSessionKey: parentSessionKey)
            case .stop: self.reviewScheduler.cancel(parentSessionKey: parentSessionKey, reason: .stopButton)
            }
        }

        // Hydrate per-window draft queues from disk-persisted queues so messages
        // typed-while-streaming survive an app relaunch.
        for (key, queue) in persistedQueues where window.draftQueues[key] == nil {
            window.draftQueues[key] = queue
        }

        if let projectId = selectingProjectId,
           let project = projects.first(where: { $0.id == projectId })
        {
            selectProject(project, in: window)
        } else if let savedId = workspaceDefaults.string(for: "selectedProjectId"),
                  let uuid = UUID(uuidString: savedId),
                  let project = sessionProject(id: uuid)
        {
            selectProject(project, in: window)
        } else if let first = projects.first {
            selectProject(first, in: window)
        }

        // Show the task board as the landing view on launch, even after restoring a
        // project. `selectProject` clears `generalRoute` for normal switches; re-set it
        // here so the user lands on the board rather than a fresh chat.
        window.generalRoute = .tasks
        #if DEBUG
        if AppSupport.isUnitTesting, ProcessInfo.processInfo.environment["RXCODE_UI_TEST_COMPOSER_CATALOG"] != nil {
            window.generalRoute = nil
        }
        #endif

        window.isInitialized = true
        if let request = window.pendingConversationRequest {
            window.pendingConversationRequest = nil
            openConversation(request, in: window)
        }
    }

    /// Starts the Autopilot-backed reads that power repo import, hook banners,
    /// and briefing-card chips. This intentionally runs during app
    /// initialization so the desktop loading screen can hide most of the network
    /// latency instead of waiting for sidebar views to appear.
    func startAutopilotWarmup() {
        Task { [weak self] in
            await self?.refreshAutopilotLaunchData()
        }
    }

    private func refreshAutopilotLaunchData() async {
        guard isSignedIn else { return }

        async let repos: Void = loadRepos()
        async let secrets: Void = refreshSecretsStatuses()
        async let docs: Void = refreshDocsStatuses()
        async let ciUpdates: Void = refreshCIStatuses()
        async let releases: Void = refreshReleaseStatuses()
        async let models: Void = refreshFlowcyModels()

        _ = await (repos, secrets, docs, ciUpdates, releases, models)
    }

    func seedUITestBriefingIfRequested() {
        guard ProcessInfo.processInfo.environment["RXCODE_UI_TEST_SEED_BRIEFING"] == "1",
              let project = projects.first else {
            return
        }

        let branch = "main"
        threadStore.upsertThreadSummary(
            sessionId: "rxcode-ui-test-seeded-briefing-thread",
            projectId: project.id,
            branch: branch,
            title: "UI Test Seed Thread",
            summary: "Seeded thread summary for the briefing new-thread acceptance path."
        )
        threadStore.upsertBranchBriefing(
            projectId: project.id,
            branch: branch,
            briefing: "Seeded briefing for the local UI acceptance test."
        )
        threadSummaryRevision &+= 1
        branchBriefingRevision &+= 1
    }

    #if DEBUG
    private func seedAgentsHistoryUITest() async throws {
        UserDefaults.standard.set(false, forKey: "historyShowAllProjects")
        UserDefaults.standard.set(false, forKey: "historyShowArchived")
        let root = AppSupport.workspaceScopedURL(id: activeWorkspace.id)
        let repository = root.appending(path: "Repository")
        try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
        let project = Project(name: "History Repository", path: repository.path)
        try await persistence.saveProjects([project])
        let rows = [
            ("project-chat", project.id, "Saved repository chat", "Repository transcript content", false),
            ("global-chat", Project.globalChatID, "Saved global chat", "Global transcript content", false),
            ("archived-chat", Project.globalChatID, "Archived conversation", "Archived transcript content", true),
        ]
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        for (id, owner, title, content, archived) in rows {
            // Write the old per-project layout so history exercises the upgrade path.
            let directory = root.appending(path: "sessions/\(owner.uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let session = ChatSession(id: id, projectId: owner, title: title,
                                      messages: [ChatMessage(role: .user, content: content)],
                                      origin: .legacyRxCode, isArchived: archived)
            try encoder.encode(session).write(to: directory.appending(path: "\(id).json"), options: .atomic)
        }
        for summary in await persistence.loadAllLegacySessionSummaries() { threadStore.upsert(summary) }
    }
    #endif

}

// MARK: - Default Permission Mode

extension AppState {
    /// Auto is the default permission mode. Ask used to be the default and was
    /// written back on every launch, so a stored Ask can't be told apart from an
    /// untouched setting: each workspace moves from Ask to Auto once, and a later
    /// Ask choice sticks.
    nonisolated static func storedPermissionMode(_ defaults: WorkspaceDefaults) -> PermissionMode {
        let migrationKey = "permissionModeAutoDefaultMigrated"
        let stored = defaults.string(for: "selectedPermissionMode").flatMap(PermissionMode.init(rawValue:))
        guard !defaults.bool(for: migrationKey, default: false) else { return stored ?? .auto }
        defaults.set(true, for: migrationKey)
        guard let stored, stored != .default else { return .auto }
        return stored
    }
}
