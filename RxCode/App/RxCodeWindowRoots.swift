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
            if appState.isInitialized, windowState.isInitialized {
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
            await appState.initialize()
            guard !Task.isCancelled else { return }
            windowState.isProjectWindow = true
            appState.setupChatBridge(chatBridge, for: windowState)
            await appState.initializeWindow(windowState, selectingProjectId: projectId)
            // Apply pending notification navigation (new window case)
            if let sessionId = appState.pendingNotificationSession.removeValue(forKey: projectId) {
                appState.openConversation(.thread(id: sessionId, projectID: projectId), in: windowState)
            }
        }
        // Apply pending notification navigation (already-open window case)
        .onChange(of: appState.pendingNotificationSession[projectId]) { _, sessionId in
            guard let sessionId else { return }
            appState.openConversation(.thread(id: sessionId, projectID: projectId), in: windowState)
            appState.pendingNotificationSession.removeValue(forKey: projectId)
        }
    }
}

// MARK: - Chat Window Root

/// Dedicated conversation window, with its own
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
    @SceneStorage("conversationWindowSession") private var restoredSessionID: String?

    private var appState: AppState { workspaceManager.appState(for: workspaceID) }
    private var workspaceAvailable: Bool {
        workspaceManager.workspaces.contains { $0.id == workspaceID }
    }

    var body: some View {
        ZStack {
            if !workspaceAvailable {
                ContentUnavailableView("Workspace Unavailable", systemImage: "folder.badge.questionmark")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if appState.isInitialized, windowState.isInitialized {
                AgentHubView()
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
        .onAppear { if workspaceAvailable { workspaceManager.markFrontmost(workspaceID) } }
        .onChange(of: controlActiveState) { _, state in
            if state == .key, workspaceAvailable { workspaceManager.markFrontmost(workspaceID) }
        }
        .onChange(of: windowState.currentSessionId) { _, id in
            if windowState.isInitialized { restoredSessionID = id ?? "" }
        }
        .task {
            guard workspaceAvailable, !windowState.isInitialized else { return }
            await appState.initialize()
            guard !Task.isCancelled else { return }
            appState.setupChatBridge(chatBridge, for: windowState)
            let threadID = (restoredSessionID ?? sessionId).flatMap { $0.isEmpty ? nil : $0 }
            let request: ConversationRequest = threadID.map { .thread(id: $0, inAgents: true) }
                ?? .newWorkspaceChat(localModelID: localModelID)
            appState.openConversation(request, in: windowState)
            await appState.initializeWindow(windowState)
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
