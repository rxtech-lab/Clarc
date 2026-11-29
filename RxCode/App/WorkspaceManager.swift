import Foundation
import RxCodeCore

/// Owns the process-global `AppCore` and vends one `AppState` per workspace.
///
/// Each open workspace window binds to the `AppState` returned by
/// `appState(for:)`; instances are cached for the app's lifetime so reopening a
/// workspace window reuses its state (and any in-flight chats keep running).
///
/// Global surfaces that aren't tied to a single window — the menu bar, Settings,
/// mobile sync — follow `frontmostAppState`, i.e. whichever workspace window is
/// currently key.
@Observable
@MainActor
final class WorkspaceManager {
    let core: AppCore

    /// One AppState per workspace id, created lazily on first access.
    private var appStatesByWorkspaceID: [String: AppState] = [:]

    /// Workspace id of the key/frontmost window. Global surfaces follow this.
    var frontmostWorkspaceID: String

    /// Workspace that currently owns mobile sync (the inbound mobile-request
    /// observers + resolvers). Follows the frontmost window.
    private var mobileSyncOwnerID: String?
    /// Whether `MobileSyncService.start()` has run (it is process-global and not
    /// idempotent, so it must fire exactly once).
    private var didStartMobileSync = false

    init() {
        let core = AppCore()
        self.core = core
        self.frontmostWorkspaceID = core.workspaceRegistry.load().active.id
        PetController.shared.bind(to: self)
    }

    /// Known workspaces — source of truth is the shared registry.
    var workspaces: [AppWorkspace] { core.workspaceRegistry.load().all }

    /// Clears cached rows in every workspace, including unopened workspaces.
    func clearCachedData() async throws {
        let allWorkspaces = workspaces
        for workspace in allWorkspaces {
            let state = appState(for: workspace.id)
            try state.threadStore.clearCachedRecords()
            await state.searchService.clearCachedIndex()
            state.branchBriefingRevision &+= 1
            state.threadSummaryRevision &+= 1
        }
        try await CacheStorageService.shared.clearFileCaches(
            workspaceURLs: allWorkspaces.map(\.storageURL)
        )
        await ACPIconCache.shared.clear()
        for workspace in allWorkspaces {
            await appState(for: workspace.id).reloadBriefingDocuments()
        }
    }

    /// Returns the AppState bound to `workspaceID`, creating it on first use.
    /// Falls back to the registry's active workspace when the id is unknown.
    func appState(for workspaceID: String) -> AppState {
        if let existing = appStatesByWorkspaceID[workspaceID] {
            return existing
        }
        let snapshot = core.workspaceRegistry.load()
        let workspace = snapshot.all.first { $0.id == workspaceID } ?? snapshot.active
        let appState = AppState(core: core, workspace: workspace)
        appStatesByWorkspaceID[workspace.id] = appState
        appState.desktopWidgetsActive = workspace.id == frontmostWorkspaceID
        if workspace.id == frontmostWorkspaceID {
            bindMemoryMCPServer(to: appState)
        }
        return appState
    }

    /// AppState for the frontmost workspace window — used by global surfaces.
    var frontmostAppState: AppState { appState(for: frontmostWorkspaceID) }

    /// Every AppState created so far, frontmost workspace first.
    var loadedAppStates: [AppState] {
        let front = appStatesByWorkspaceID[frontmostWorkspaceID]
        let others = appStatesByWorkspaceID
            .filter { $0.key != frontmostWorkspaceID }
            .sorted { $0.key < $1.key }
            .map(\.value)
        return (front.map { [$0] } ?? []) + others
    }

    /// Whether an AppState has already been created for this workspace.
    func hasAppState(for workspaceID: String) -> Bool {
        appStatesByWorkspaceID[workspaceID] != nil
    }

    /// Mark a workspace window as frontmost (called from window focus tracking).
    /// Moves mobile-sync ownership to the new frontmost workspace.
    func markFrontmost(_ workspaceID: String) {
        appStatesByWorkspaceID[frontmostWorkspaceID]?.desktopWidgetsActive = false
        frontmostWorkspaceID = workspaceID
        let state = appState(for: workspaceID)
        state.desktopWidgetsActive = true
        state.scheduleDesktopWidgetUpdate()
        transferMobileSyncOwnership(to: workspaceID)
        bindMemoryMCPServer(to: appState(for: workspaceID))
        PetController.shared.bind(to: self)
        PetController.shared.refreshPetState()
    }

    private func bindMemoryMCPServer(to appState: AppState) {
        guard !AppSupport.isUnitTesting else { return }
        let defaults = UserDefaults.standard
        let enabled = defaults.bool(forKey: IDEMCPServer.memoryAPIEnabledDefaultsKey)
        let savedPort = defaults.integer(forKey: IDEMCPServer.memoryAPIPortDefaultsKey)
        let port = savedPort == 0 ? IDEMCPServer.memoryAPIDefaultPort : savedPort
        let exposedTools = IDEMCPServer.exposedTools(
            from: defaults.string(forKey: IDEMCPServer.exposedToolsDefaultsKey)
        )
        Task {
            await appState.configureMemoryMCPServer(
                enabled: enabled,
                port: port,
                exposedTools: exposedTools
            )
        }
    }

    /// Hand mobile-sync ownership to `workspaceID`, tearing it down on the
    /// previous owner. Starts the (non-idempotent) mobile service once.
    private func transferMobileSyncOwnership(to workspaceID: String) {
        guard !AppSupport.isTestProcess else { return }
        guard mobileSyncOwnerID != workspaceID else { return }
        if let previous = mobileSyncOwnerID, let previousState = appStatesByWorkspaceID[previous] {
            previousState.unbindMobileSyncOwnership()
        }
        appState(for: workspaceID).bindMobileSyncOwnership()
        mobileSyncOwnerID = workspaceID

        if !didStartMobileSync {
            MobileSyncService.shared.voiceCalls.install(workspaces: self)
            MobileSyncService.shared.start()
            didStartMobileSync = true
        }
    }

    /// Drop a cached AppState (e.g. when its workspace is deleted). If the
    /// deleted workspace was frontmost, fall back to Personal so global surfaces
    /// resolve to a valid workspace.
    func discard(_ workspaceID: String) {
        appStatesByWorkspaceID[workspaceID]?.unbindMobileSyncOwnership()
        appStatesByWorkspaceID[workspaceID] = nil
        if mobileSyncOwnerID == workspaceID {
            mobileSyncOwnerID = nil
        }
        if frontmostWorkspaceID == workspaceID {
            markFrontmost(AppWorkspace.personalID)
        }
    }
}
