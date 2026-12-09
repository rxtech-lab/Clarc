import RxCodeChatKit
import RxCodeCore
import SwiftUI
import TipKit

// MARK: - Project Window Root

struct ProjectWindowRoot: View {
    let workspaceManager: WorkspaceManager
    let workspaceID: String
    let projectId: UUID
    @Environment(\.controlActiveState) private var controlActiveState
    @State private var windowState = WindowState()
    @State private var chatBridge = ChatBridge()

    private var appState: AppState { workspaceManager.appState(for: workspaceID) }

    var body: some View {
        ZStack {
            if appState.isInitialized {
                MainView()
                    .environment(workspaceManager)
                    .environment(chatBridge)
                    .modifier(WorkspaceBrowserHost(appState: appState, windowState: windowState))
                    .generatedVideoSheet(windowState)
                    .environment(appState)
                    .environment(windowState)
                    .localStudioSettingsSheet(windowState, appState: appState)
                    .transition(.opacity)
            } else {
                LoadingView()
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.3), value: appState.isInitialized)
        .onAppear {
            windowState.isProjectWindow = true
            workspaceManager.markFrontmost(workspaceID)
            appState.registerOpenProjectWindow(projectId)
        }
        .onChange(of: controlActiveState) { _, state in
            if state == .key { workspaceManager.markFrontmost(workspaceID) }
        }
        .onDisappear { appState.unregisterOpenProjectWindow(projectId) }
        .task {
            // Wait for the main window's AppState.initialize() to finish before
            // running per-window setup. State-restoration can spawn this window
            // before the main window has finished booting.
            while !appState.isInitialized {
                try? await Task.sleep(nanoseconds: 50000000)
            }
            windowState.isProjectWindow = true
            appState.setupChatBridge(chatBridge, for: windowState)
            await appState.initializeWindow(windowState, selectingProjectId: projectId)
            // Apply pending notification navigation (new window case)
            if let sessionId = appState.pendingNotificationSession.removeValue(forKey: projectId) {
                windowState.currentSessionId = sessionId
            }
        }
        // Apply pending notification navigation (already-open window case)
        .onChange(of: appState.pendingNotificationSession[projectId]) { _, sessionId in
            guard let sessionId else { return }
            windowState.currentSessionId = sessionId
            appState.pendingNotificationSession.removeValue(forKey: projectId)
        }
    }
}

// MARK: - Chat Window Root

/// Standalone window hosting only the global Chat tab, with its own
/// `WindowState` so it chats independently of the main window.
struct ChatWindowRoot: View {
    let workspaceManager: WorkspaceManager
    let workspaceID: String
    let instanceID: UUID
    var sessionId: String? = nil
    var localModelID: String? = nil
    @Environment(\.controlActiveState) private var controlActiveState
    @State private var windowState = WindowState()
    @State private var chatBridge = ChatBridge()

    private var appState: AppState { workspaceManager.appState(for: workspaceID) }

    var body: some View {
        ZStack {
            if appState.isInitialized, windowState.isInitialized {
                GlobalChatView()
                    .modifier(WindowRepositoryStatus())
                    .fileInspectorSheet(windowState)
                    .hookUI()
                    .environment(workspaceManager)
                    .environment(chatBridge)
                    .modifier(WorkspaceBrowserHost(appState: appState, windowState: windowState, browserSheetID: instanceID))
                    .sheet(item: Bindable(appState).localModelSheetRequest) { request in
                        LocalModelsSheet(initialModel: request)
                            .localModelsSheetFrame()
                            .environment(appState)
                    }
                    .generatedVideoSheet(windowState)
                    .environment(appState)
                    .environment(windowState)
                    .localStudioSettingsSheet(windowState, appState: appState)
                    .navigationTitle(navigationTitleText)
                    .transition(.opacity)
            } else {
                // Plain spinner rather than `LoadingView`: the splash hides the
                // window's title bar and traffic lights, which this short-lived
                // loading phase could leave hidden.
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(ClaudeTheme.background)
                    .transition(.opacity)
            }
        }
        .frame(minWidth: 480, minHeight: 400)
        .animation(.easeInOut(duration: 0.3), value: windowState.isInitialized)
        .onAppear { workspaceManager.markFrontmost(workspaceID) }
        .onChange(of: controlActiveState) { _, state in
            if state == .key { workspaceManager.markFrontmost(workspaceID) }
        }
        .task {
            // The main window may still be booting AppState (e.g. on state restoration).
            while !appState.isInitialized {
                try? await Task.sleep(nanoseconds: 50000000)
            }
            appState.setupChatBridge(chatBridge, for: windowState)
            await appState.initializeWindow(windowState)
            appState.openGlobalChat(in: windowState)
            if let sessionId {
                appState.selectSession(id: sessionId, inChatTab: true, in: windowState)
            } else if let localModelID {
                windowState.sessionAgentProvider = .localAgent
                windowState.sessionModel = localModelID
                windowState.requestInputFocus = true
            }
        }
    }

    private var navigationTitleText: String {
        if let id = windowState.currentSessionId,
           let title = appState.allSessionSummaries.first(where: { $0.id == id })?.title,
           !title.isEmpty {
            return title
        }
        return String(localized: "Chat")
    }
}

// MARK: - Terminal Window Root

struct TerminalWindowRoot: View {
    let path: String
    @State private var process = TerminalProcess()
    @State private var resetID = UUID()
    @State private var focusID: UUID? = UUID()

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "apple.terminal")
                    .foregroundStyle(ClaudeTheme.accent)
                Text(path.isEmpty ? "Terminal" : URL(fileURLWithPath: path).lastPathComponent)
                    .font(.system(size: ClaudeTheme.size(13), weight: .medium, design: .monospaced))
                    .foregroundStyle(ClaudeTheme.textPrimary)

                Spacer()

                Button {
                    process.terminate()
                    process = TerminalProcess()
                    resetID = UUID()
                    focusID = UUID()
                } label: {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.system(size: ClaudeTheme.size(11), weight: .medium))
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .help("Reset Terminal")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            ClaudeThemeDivider()

            EmbeddedTerminalView(
                executable: "/bin/zsh",
                arguments: ["-il"],
                currentDirectory: path.isEmpty ? nil : path,
                process: process,
                focusTrigger: focusID
            )
            .id(resetID)
            .padding(8)
            .background(ClaudeTheme.codeBackground)
        }
        .frame(minWidth: 600, idealWidth: 900, minHeight: 400, idealHeight: 600)
        .background(ClaudeTheme.surfaceElevated)
    }
}
