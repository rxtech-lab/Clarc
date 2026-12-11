import RxCodeChatKit
import RxCodeCore
import SwiftUI
import TipKit

// MARK: - FocusedValues

private struct StartNewChatKey: FocusedValueKey {
    typealias Value = () -> Void
}

private struct ShowWhatsNewKey: FocusedValueKey {
    typealias Value = () -> Void
}

extension FocusedValues {
    var startNewChat: (() -> Void)? {
        get { self[StartNewChatKey.self] }
        set { self[StartNewChatKey.self] = newValue }
    }

    var showWhatsNew: (() -> Void)? {
        get { self[ShowWhatsNewKey.self] }
        set { self[ShowWhatsNewKey.self] = newValue }
    }
}

// MARK: - App

@MainActor
final class ChatTerminationDelegate: NSObject, NSApplicationDelegate {
    weak var workspaces: WorkspaceManager?
    var settingsHelpSearch: SettingsHelpSearch?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let settingsHelpSearch {
            NSApp.registerUserInterfaceItemSearchHandler(settingsHelpSearch)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let active = workspaces?.loadedAppStates.filter {
            $0.agentHubHasUnsavedChanges || $0.sessionActivity.values.contains(where: \.isStreaming)
        } ?? []
        guard !active.isEmpty else { return .terminateNow }
        Task {
            for workspace in active {
                await workspace.checkpointActiveTurns()
                await workspace.flushAgentHub()
            }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

@main
struct RxCodeApp: App {
    @NSApplicationDelegateAdaptor(ChatTerminationDelegate.self) private var terminationDelegate
    @State private var workspaceManager: WorkspaceManager
    @State private var settingsNavigation: SettingsNavigation
    @AppStorage("showMenuBarExtra") private var showMenuBarExtra: Bool = true

    private let updateService = UpdateService.shared

    init() {
        ProcessResourceLimits.raiseOpenFileLimit()
        if !AppSupport.isTestProcess {
            AppSupport.migrateSigningPreferencesIfNeeded()
        }
        let manager = WorkspaceManager()
        let navigation = SettingsNavigation()
        _workspaceManager = State(initialValue: manager)
        _settingsNavigation = State(initialValue: navigation)
        terminationDelegate.workspaces = manager
        terminationDelegate.settingsHelpSearch = SettingsHelpSearch(navigation: navigation)
        #if DEBUG
        if ReminderRecording.enabled {
            UserDefaults.standard.set(true, forKey: "onboardingCompleted")
        }
        if AppSupport.isScreenshotCapture {
            UserDefaults.standard.set(true, forKey: "onboardingCompleted")
            UserDefaults.standard.set(false, forKey: "showMenuBarExtra")
            UserDefaults.standard.set(["en"], forKey: "AppleLanguages")
        }
        #endif
        if !AppSupport.isTestProcess {
            FirebaseBootstrap.configure()
        }
        try? Tips.configure([
            .displayFrequency(.immediate),
            .datastoreLocation(.applicationDefault),
        ])
    }

    /// AppState for the frontmost workspace window. Global scenes (Settings,
    /// menu bar, the Theme command) act on whichever workspace is currently key.
    private var appState: AppState { workspaceManager.frontmostAppState }

    var body: some Scene {
        WindowGroup(id: "workspace-window", for: WorkspaceWindowValue.self) { $value in
            MainWindowRoot(
                workspaceManager: workspaceManager,
                workspaceID: value.workspaceID
            )
            .focusable(false)
            .environment(settingsNavigation)
            .modifier(SettingsOpeningAction(navigation: settingsNavigation))
            .modifier(CacheStoragePresenter(workspaceManager: workspaceManager))
            .modifier(DownloadWindowPresenter())
            .modifier(PetWindowPresenter(workspaceManager: workspaceManager))
            .appThemeForeground()
        } defaultValue: {
            WorkspaceWindowValue(workspaceID: workspaceManager.frontmostWorkspaceID)
        }
        #if DEBUG
        .defaultSize(width: AppSupport.isScreenshotCapture ? 1440 : 1000,
                     height: AppSupport.isScreenshotCapture ? 900 : 700)
        #else
        .defaultSize(width: 1000, height: 700)
        #endif
        .defaultLaunchBehavior(.presented)
        .commands {
            WindowActionCommands(updateService: updateService)
            #if DEBUG
            if ReminderRecording.enabled {
                CommandMenu("Recording") {
                    Button("Show Reminder Alerts") { Task { await appState.showRecordingReminders() } }
                    Button("Open Release Checklist") { appState.openRecordingDocument("Release checklist.txt") }
                    Button("Open Draft Help") { appState.openRecordingDocument("Help.md") }
                }
            }
            #endif
            CommandMenu("Theme") {
                ForEach(AppTheme.allCases) { theme in
                    Button {
                        appState.selectedTheme = theme
                    } label: {
                        Text(theme.displayName)
                    }
                    .disabled(appState.selectedTheme == theme)
                }
            }
            AutomationCommands()
            LocalAgentCommands()
            PetCommands(controller: .shared)
            DocumentationCommands(appState: appState)
        }

        // Dedicated project window — opened on double-click
        WindowGroup(id: "project-window", for: ProjectWindowValue.self) { $value in
            if let id = value?.projectId {
                ProjectWindowRoot(
                    workspaceManager: workspaceManager,
                    workspaceID: value?.workspaceID ?? workspaceManager.frontmostWorkspaceID,
                    projectId: id
                )
                .focusable(false)
                .environment(settingsNavigation)
                .modifier(CacheStoragePresenter(workspaceManager: workspaceManager))
                .modifier(DownloadWindowPresenter())
                .appThemeForeground()
            }
        }
        .defaultSize(width: 1000, height: 700)

        // Detached chat window — opened from the sidebar Chat row's context menu.
        WindowGroup(id: "chat-window", for: ChatWindowValue.self) { $value in
            if let value {
                ChatWindowRoot(
                    workspaceManager: workspaceManager,
                    workspaceID: value.workspaceID ?? workspaceManager.frontmostWorkspaceID,
                    instanceID: value.instanceId,
                    sessionId: value.sessionId,
                    localModelID: value.localModelID
                )
                .focusable(false)
                .environment(settingsNavigation)
                .modifier(CacheStoragePresenter(workspaceManager: workspaceManager))
                .modifier(DownloadWindowPresenter())
                .appThemeForeground()
            }
        }
        .defaultSize(width: 1200, height: 800)
        .windowStyle(.hiddenTitleBar)

        WindowGroup("Design Studio", id: "design-studio-window", for: DesignStudioWindowValue.self) { $value in
            if let value {
                DesignStudioRoot(app: workspaceManager.appState(for: value.workspaceID), planID: value.planID)
                    .modifier(CacheStoragePresenter(workspaceManager: workspaceManager))
                    .modifier(DownloadWindowPresenter())
                    .appThemeForeground()
            }
        }
        .defaultSize(width: 1400, height: 900)
        .windowStyle(.hiddenTitleBar)

        // Detached General-route window — opened from the sidebar Projects,
        // Briefing, and Scheduled rows' context menus.
        WindowGroup(id: "route-window", for: GeneralRouteWindowValue.self) { $value in
            if let value {
                GeneralRouteWindowRoot(
                    workspaceManager: workspaceManager,
                    workspaceID: value.workspaceID ?? workspaceManager.frontmostWorkspaceID,
                    instanceID: value.instanceId,
                    route: value.route,
                    taskDetailProjectId: value.taskDetailProjectId
                )
                .focusable(false)
                .environment(settingsNavigation)
                .modifier(CacheStoragePresenter(workspaceManager: workspaceManager))
                .modifier(DownloadWindowPresenter())
                .appThemeForeground()
            }
        }
        .defaultSize(width: 1000, height: 700)
        .windowStyle(.hiddenTitleBar)

        // Full Git workflow window with in-place project switching.
        WindowGroup(id: "git-window", for: GitWindowValue.self) { $value in
            Group {
                if let checkout = Binding($value) {
                    GitWindowRoot(workspaceManager: workspaceManager, value: checkout)
                } else {
                    GitNewTabView { project in
                        value = GitWindowValue(path: project.path, workspaceID: appState.activeWorkspace.id, projectID: project.id)
                    }
                    .environment(appState)
                }
            }
            .background(GitWindowTabAccessor())
            .modifier(CacheStoragePresenter(workspaceManager: workspaceManager))
            .modifier(DownloadWindowPresenter())
            .appThemeForeground()
        }
        .defaultSize(width: 1280, height: 800)

        // Detached terminal window — opened from the toolbar.
        WindowGroup(id: "terminal-window", for: TerminalWindowValue.self) { $value in
            TerminalWindowRoot(path: value?.path ?? "")
                .modifier(CacheStoragePresenter(workspaceManager: workspaceManager))
                .modifier(DownloadWindowPresenter())
                .appThemeForeground()
        }
        .defaultSize(width: 900, height: 600)

        Settings {
            SettingsWindowRoot(appState: appState)
                .environment(workspaceManager)
                .environment(settingsNavigation)
                .modifier(CacheStoragePresenter(workspaceManager: workspaceManager))
                .modifier(DownloadWindowPresenter())
                .modifier(PetWindowPresenter(workspaceManager: workspaceManager))
                .appThemeForeground()
        }

        // Standalone Automation windows, opened from the "Automation" menu.
        Window("Flowcy", id: "autopilot-window") {
            AutopilotWindowRoot(appState: appState)
                .modifier(CacheStoragePresenter(workspaceManager: workspaceManager))
                .modifier(DownloadWindowPresenter())
                .appThemeForeground()
        }
        .commandsRemoved()
        .defaultSize(width: 720, height: 640)

        Window("Hooks", id: "hooks-window") {
            HooksWindowRoot(appState: appState)
                .modifier(CacheStoragePresenter(workspaceManager: workspaceManager))
                .modifier(DownloadWindowPresenter())
                .appThemeForeground()
        }
        .commandsRemoved()
        .defaultSize(width: 760, height: 620)

        Window("Custom Context Menus", id: "custom-menus-window") {
            CustomMenusWindowRoot(appState: appState)
                .modifier(CacheStoragePresenter(workspaceManager: workspaceManager))
                .modifier(DownloadWindowPresenter())
                .appThemeForeground()
        }
        .commandsRemoved()
        .defaultSize(width: 720, height: 620)

        // Local model and runtime management, opened from the "Resources" menu.
        Window("Local Models", id: LocalAgentWindows.modelsID) {
            LocalModelsSheet(showsDoneButton: false)
                .frame(minWidth: LocalModelsSheet.minSize.width, minHeight: LocalModelsSheet.minSize.height)
                .environment(appState)
                .modifier(DownloadWindowPresenter())
                .appThemeForeground()
        }
        .commandsRemoved()
        .defaultSize(LocalModelsSheet.idealSize)

        Window("Runtimes", id: LocalAgentWindows.runtimesID) {
            LocalRuntimesSheet(showsDoneButton: false)
                .frame(minWidth: 620, minHeight: 520)
                .environment(appState)
                .modifier(DownloadWindowPresenter())
                .appThemeForeground()
        }
        .commandsRemoved()
        .defaultSize(width: 680, height: 580)

        // Desktop Pet voice companion window.
        PetCompanionScene(appState: appState, workspaceManager: workspaceManager)

        // Download and install progress for agents, ACP clients and local models.
        Window("Downloads", id: DownloadsWindow.id) {
            DownloadsWindow()
                .environment(appState)
                .appThemeForeground()
        }
        .commandsRemoved()
        .defaultSize(width: 520, height: 420)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)

        MenuBarExtra(isInserted: $showMenuBarExtra) {
            MenuBarContentView()
                .environment(appState)
                .environment(workspaceManager)
                .appThemeForeground()
        } label: {
            MenuBarLabel()
                .environment(appState)
        }
        .menuBarExtraStyle(.window)
    }
}

/// Focus changes update the menu commands without rebuilding the app's window scenes.
private struct WindowActionCommands: Commands {
    let updateService: UpdateService
    @FocusedValue(\.startNewChat) private var startNewChat
    @FocusedValue(\.showCacheStorage) private var showCacheStorage
    @FocusedValue(\.windowPreviewCapture) private var windowPreviewCapture

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Chat") {
                startNewChat?()
            }
            .keyboardShortcut("n", modifiers: .command)
        }
        CommandGroup(after: .appInfo) {
            Button("Check for Updates...") {
                updateService.checkForUpdates()
            }
            Button("Clear Cached Data…") { showCacheStorage?() }
                .disabled(showCacheStorage == nil)
        }
        CommandGroup(after: .toolbar) {
            Button("Preview a Window…") { windowPreviewCapture?.chooseWindow() }
                .disabled(windowPreviewCapture == nil)
        }
    }
}

/// `openURL` handler shared by full workspace windows: routes RxCode setup
/// deep links to the matching sheet and everything else to `openMarkdownLink`.
@MainActor
func workspaceOpenURLAction(
    appState: AppState,
    windowState: WindowState,
    openDocument: ((URL) -> Void)? = nil,
    openWebPage: @escaping (URL) -> Void
) -> OpenURLAction {
    OpenURLAction { url in
        if let link = ThreadDeepLink(url) {
            appState.openConversation(.thread(id: link.sessionID, projectID: link.projectID), in: windowState)
            return .handled
        }
        if let request = LocalModelSheetRequest.parse(url) {
            appState.localModelSheetRequest = request
            return .handled
        }
        if let docs = DocsDeepLink.parse(url), docs.action == .setup {
            appState.docsSetupRequest = DocsSetupRequest(repoFullName: docs.repoFullName)
            return .handled
        }
        if let release = ReleaseDeepLink.parse(url), release.action == .setup {
            appState.releaseSetupRequest = ReleaseSetupRequest(repoFullName: release.repoFullName)
            return .handled
        }
        if let request = SecretsDeepLink.parse(url) {
            appState.secretsSetupRequest = request
            return .handled
        }
        if let request = CIUpdateDeepLink.parse(url) {
            appState.ciSetupRequest = request
            return .handled
        }
        return openMarkdownLink(url, in: windowState, openDocument: openDocument, openWebPage: openWebPage)
    }
}

@MainActor
private func openMarkdownLink(
    _ url: URL,
    in windowState: WindowState,
    openDocument: ((URL) -> Void)?,
    openWebPage: (URL) -> Void
) -> OpenURLAction.Result {
    if let fileLink = LocalFileLink.parse(url) {
        let fileName = URL(fileURLWithPath: fileLink.path).lastPathComponent
        // The inspector previews text; videos get a player.
        if GeneratedVideoSheet.canPlay(path: fileLink.path) {
            windowState.playingVideo = PreviewFile(path: fileLink.path, name: fileName)
            return .handled
        }
        // Windows with a right inspector preview regular files there instead of a sheet.
        var isDirectory: ObjCBool = false
        if let openDocument,
           FileManager.default.fileExists(atPath: fileLink.path, isDirectory: &isDirectory),
           !isDirectory.boolValue {
            openDocument(URL(fileURLWithPath: fileLink.path))
            return .handled
        }
        windowState.inspectorFile = PreviewFile(
            path: fileLink.path,
            name: fileName.isEmpty ? fileLink.path : fileName
        )
        return .handled
    }

    var finalURL = url
    if url.scheme == nil || url.scheme!.isEmpty {
        finalURL = URL(string: "https://\(url.absoluteString)") ?? url
    }
    if WorkspaceBrowser.isWebURL(finalURL) {
        openWebPage(finalURL)
        return .handled
    }
    return .systemAction
}

// MARK: - Settings Window Root

struct SettingsWindowRoot: View {
    let appState: AppState
    @State private var windowState = WindowState()

    var body: some View {
        SettingsView()
            .background(SettingsWindowToolbar())
            .containerBackground(ClaudeTheme.background, for: .window)
            .environment(appState)
            .environment(windowState)
    }
}

/// SwiftUI's Settings scene installs a preferences-style toolbar on its NSWindow.
private struct SettingsWindowToolbar: NSViewRepresentable {
    final class Anchor: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.toolbarStyle = .unified
        }
    }

    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ view: Anchor, context: Context) {}
}

// MARK: - Automation Commands

/// "Automation" menu in the top menu bar, opening the Autopilot, Hooks, and
/// Custom Context Menu management UIs as standalone windows.
struct AutomationCommands: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandMenu("Automation") {
            Button("Flowcy") { openWindow(id: "autopilot-window") }
            Button("Hooks") { openWindow(id: "hooks-window") }
            Button("Custom Context Menus") { openWindow(id: "custom-menus-window") }
        }
    }
}

// MARK: - Local Agent Commands

enum LocalAgentWindows {
    static let modelsID = "local-models-window"
    static let runtimesID = "local-runtimes-window"
}

/// "Resources" menu in the top menu bar, opening local model and runtime
/// management as standalone windows.
struct LocalAgentCommands: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandMenu("Resources") {
            Button("Downloads") { openWindow(id: DownloadsWindow.id) }
                .keyboardShortcut("l", modifiers: [.command, .option])
            Divider()
            Button("Manage Models…") { openWindow(id: LocalAgentWindows.modelsID) }
            Button("Manage Runtimes…") { openWindow(id: LocalAgentWindows.runtimesID) }
        }
    }
}

// MARK: - Automation Window Roots

struct AutopilotWindowRoot: View {
    let appState: AppState

    var body: some View {
        AutopilotSettingsTab()
            .environment(appState)
            .frame(minWidth: 560, minHeight: 480)
    }
}

struct HooksWindowRoot: View {
    let appState: AppState

    var body: some View {
        ScrollView {
            HooksSettingsSection()
                .environment(appState)
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minWidth: 560, minHeight: 360)
    }
}

struct CustomMenusWindowRoot: View {
    let appState: AppState

    var body: some View {
        ScrollView {
            CustomMenusSettingsSection()
                .environment(appState)
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minWidth: 560, minHeight: 420)
    }
}
