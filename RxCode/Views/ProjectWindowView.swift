import SwiftUI
import RxCodeCore
import RxCodeChatKit

/// Dedicated project window — shares AppState, WindowState.isProjectWindow = true
struct ProjectWindowView: View {
    @Environment(AppState.self) private var appState
    @Environment(WindowState.self) private var windowState
    @State private var inspectorStarted = false
    @State private var columnVisibility: NavigationSplitViewVisibility = .all

    /// Re-runs the new-chat hooks (e.g. the Autopilot `.env` banner) whenever the
    /// open project, repository link, or active session changes, so the banner
    /// appears when opening chat, not only after the first message is sent.
    private var newChatHookKey: String {
        "\(windowState.selectedProject?.id.uuidString ?? "none")|\(windowState.selectedProject?.gitHubRepo ?? "")|\(windowState.currentSessionId ?? "new")"
    }

    private var navigationTitleText: String {
        if let route = windowState.generalRoute {
            return route.displayNameText
        }
        if let id = windowState.currentSessionId,
           let title = appState.allSessionSummaries.first(where: { $0.id == id })?.title,
           !title.isEmpty {
            return title
        }
        return windowState.selectedProject?.name ?? ""
    }

    private var showRightSidebar: Bool {
        appState.showRightSidebar
    }

    var body: some View {
        Group {
            if windowState.isInitialized {
                InspectorWorkspaceLayout(inspectorStarted: inspectorStarted) {
                    NavigationSplitView(columnVisibility: $columnVisibility) {
                        sidebarContent
                    } detail: {
                        detailContent
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background {
                        Button("") {
                            columnVisibility = (columnVisibility == .all) ? .detailOnly : .all
                        }
                        .keyboardShortcut("3", modifiers: .command)
                        .hidden()
                    }
                    .id(appState.themeRevision)
                    .navigationTitle(navigationTitleText)
                    .onChange(of: showRightSidebar) { _, isShowing in
                        if isShowing, !inspectorStarted { inspectorStarted = true }
                    }
                    .onChange(of: appState.focusMode) { _, newValue in
                        windowState.focusMode = newValue
                    }
                    .onAppear {
                        windowState.focusMode = appState.focusMode
                        if showRightSidebar { inspectorStarted = true }
                    }
                }
            } else {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(ClaudeTheme.background)
            }
        }
        .modifier(WindowRepositoryStatus())
        .onAppear {
            windowState.isProjectWindow = true
        }
        .hookUI()
        .sheet(item: Bindable(appState).localModelSheetRequest) { request in
            LocalModelsSheet(initialModel: request)
                .localModelsSheetFrame()
                .environment(appState)
        }
        .fileInspectorSheet(windowState)
        .sheet(isPresented: Binding(
            get: { windowState.linkCloudProjectId != nil },
            set: { if !$0 { windowState.linkCloudProjectId = nil } }
        )) {
            if let projectId = windowState.linkCloudProjectId {
                LinkCloudProjectSheet(projectId: projectId)
                    .environment(appState)
                    .environment(windowState)
            }
        }
        .sheet(isPresented: Bindable(windowState).showNewProjectSheet) {
            NewProjectSheet(prefersCloud: windowState.newProjectPrefersCloud)
                .environment(appState)
                .environment(windowState)
        }
        .sheet(item: Bindable(windowState).diffFile) { file in
            FileDiffView(
                filePath: file.path,
                fileName: file.name,
                editHunks: file.editHunks,
                gitDiffMode: file.gitDiffMode,
                showFullFileDiff: file.showFullFileDiff,
                originalContent: file.originalContent,
                modifiedContent: file.modifiedContent,
                preferHunks: file.preferHunks
            )
                .frame(minWidth: 1000, idealWidth: 1400, maxWidth: 1920,
                       minHeight: 600, idealHeight: 1000, maxHeight: 1200)
        }
        .alert("Error", isPresented: Bindable(windowState).showError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(LocalizedStringKey(windowState.errorMessage ?? ""))
        }
    }

    // MARK: - Sidebar

    private var sidebarContent: some View {
        VStack(spacing: 0) {
            ProjectTreeView()
        }
        .background(ClaudeTheme.sidebarBackground.ignoresSafeArea())
        .navigationSplitViewColumnWidth(min: 250, ideal: 290, max: 360)
        .toolbar(removing: .sidebarToggle)
        .toolbar {
            if columnVisibility != .detailOnly {
                ToolbarItem(placement: .automatic) {
                    SidebarToggleToolbarButton(columnVisibility: $columnVisibility)
                }
            }
        }
    }

    // MARK: - Chat Toolbar Area

    private var chatToolbarArea: some View {
        HStack(spacing: 12) {
            if let project = windowState.selectedProject {
                HStack(spacing: 5) {
                    Image(systemName: "folder.fill")
                        .font(.system(size: ClaudeTheme.size(11)))
                    Text(project.name)
                        .font(.system(size: ClaudeTheme.size(13), weight: .semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(ClaudeTheme.textOnAccent)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(ClaudeTheme.accent, in: RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusSmall))
            }

            Spacer()
            BranchPickerChip()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(ClaudeTheme.surfaceElevated)
    }

    // MARK: - Detail

    private var detailContent: some View {
        Group {
            if windowState.showingTasks {
                TaskBoardView()
            } else if windowState.showingBriefing {
                BriefingView()
            } else if windowState.generalRoute == .agents {
                AgentHubView()
            } else if windowState.generalRoute == .scheduled {
                ScheduledTasksView()
            } else if windowState.selectedProject != nil {
                VStack(spacing: 0) {
                    chatToolbarArea
                    ClaudeThemeDivider()
                    ChatView(leadingInputAccessory: {
                        ChatModelControls()
                    }, inputAccessory: {
                        ChatPermissionMenu()
                    }, bottomAccessory: {
                        RecentChatsSuggestionList()
                    }, aboveInputAccessory: {
                        VStack(spacing: 8) {
                            AgentConfirmationBanner()
                            PermissionQueueBanner()
                            ComputerUsePreviewBanner()
                            ThreadDiffBanner()
                            HookBannerHost(surface: .newProject, position: .aboveInputBox)
                        }
                    }, statusAccessory: {
                        ThreadUsageStatusAccessory()
                    })
                }
                .modifier(ChatDetailModifiers())
                .task(id: newChatHookKey) {
                    guard let project = windowState.selectedProject else { return }
                    await appState.runProjectNewChatHooks(
                        projectId: project.id,
                        sessionKey: windowState.currentSessionId ?? windowState.newSessionKey
                    )
                }
            } else {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(ClaudeTheme.background)
            }
        }
        .reportsInspectorDetailWidth(to: windowState)
        .toolbarBackground(.hidden, for: .windowToolbar)
        .toolbar(removing: .title)
        .toolbar {
            if columnVisibility == .detailOnly {
                ToolbarItem(placement: .navigation) {
                    SidebarToggleToolbarButton(columnVisibility: $columnVisibility)
                }
            }
            ToolbarItem(placement: .navigation) {
                ThreadTitlePopoverButton(title: navigationTitleText)
            }
            RxCodeToolbarContent()
        }
        .background(UnifiedTitleBarAccessor())
        .focusedValue(\.startNewChat) {
            appState.startNewChat(in: windowState)
        }
    }

}
