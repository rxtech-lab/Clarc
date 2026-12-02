import XCTest
import RxCodeChatKit
import RxCodeCore
@testable import RxCode

@MainActor
final class AppStateTests: XCTestCase {

    func testIDEQuestionsAreAdvertisedForEveryProvider() async {
        for provider in AgentProvider.allCases {
            let sessionKey = "question-tool-\(provider.rawValue)"
            var state = SessionStreamState()
            state.agentProvider = provider
            appState.sessionStates[sessionKey] = state

            // Exercise the handler used by the MCP server's tools/list response,
            // rather than only checking the static registry.
            let tools = await appState.ideAvailableTools(forSession: sessionKey)
            XCTAssertEqual(tools.filter { $0.name == "ide__ask_user" }.count, 1,
                           "IDE questions must remain available for \(provider.rawValue)")
        }
    }

    func testIDEQuestionDispatchQueuesSheetAndReturnsUserAnswer() async throws {
        let sessionKey = "ide-question-round-trip"
        let question = "Which configuration should be used?"
        let permission = appState.permission
        let (token, stream) = await permission.subscribe()
        let shown = expectation(description: "Question reaches the sheet's permission queue")
        let answered = expectation(description: "IDE tool returns the user's answer")

        let observer = Task {
            for await request in stream {
                XCTAssertEqual(request.toolName, "AskUserQuestion")
                XCTAssertEqual(request.sessionId, sessionKey)
                let parsed = try XCTUnwrap(AskUserQuestion(input: request.toolInput))
                XCTAssertEqual(parsed.questions.first?.question, question)
                XCTAssertEqual(parsed.questions.first?.options.map(\.label), ["Debug", "Release"])
                shown.fulfill()
                let response = AskUserQuestion.updatedInputJSON(
                    originalInput: request.toolInput,
                    questions: parsed.questions,
                    answers: [0: .single("Debug")]
                )
                await permission.respondAskUserQuestion(toolUseId: request.id, updatedInput: response)
                break
            }
        }
        let call = Task {
            defer { answered.fulfill() }
            return try await appState.ideHandleToolCall(
                name: "ide__ask_user",
                arguments: .object([
                    "question": .string(question),
                    "options": .array([.string("Debug"), .string("Release")]),
                ]),
                sessionKey: sessionKey
            )
        }

        await fulfillment(of: [shown, answered], timeout: 5)
        await permission.cancelPending(sessionId: sessionKey)
        observer.cancel()
        await permission.unsubscribe(token: token)
        _ = try await observer.value
        let result = try await call.value
        XCTAssertEqual(result, .object([
            "content": .array([.object([
                "type": .string("text"),
                "text": .string("User answered: Debug"),
            ])]),
        ]))
    }

    func testUnitTestsUseTemporaryAppSupport() {
        XCTAssertTrue(AppSupport.isUnitTesting)
        XCTAssertNotNil(ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"])
        XCTAssertTrue(
            AppSupport.bundleScopedURL.path.hasPrefix(FileManager.default.temporaryDirectory.path)
        )
    }

    func testRxAuthRestoreUsesAnEmptyTestSession() async {
        await appState.rxAuth.restore()
        let token = await appState.rxAuth.accessToken()
        XCTAssertFalse(appState.rxAuth.isAuthenticated)
        XCTAssertNil(token)
    }

    var persistence: MockAppStatePersistence!
    var appState: AppState!
    var window: WindowState!
    private var defaultsSnapshot: [String: Any?] = [:]

    override func setUp() async throws {
        defaultsSnapshot = [
            "selectedAgentProvider": UserDefaults.standard.object(forKey: "selectedAgentProvider"),
            "selectedModel": UserDefaults.standard.object(forKey: "selectedModel"),
            "selectedACPClientId": UserDefaults.standard.object(forKey: "selectedACPClientId"),
            "memoryMaxContextItems": UserDefaults.standard.object(forKey: "memoryMaxContextItems"),
        ]
        persistence = MockAppStatePersistence()
        appState = AppState(persistence: persistence, startBackgroundServices: false)
        window = WindowState()
    }

    override func tearDown() async throws {
        for (key, value) in defaultsSnapshot {
            if let value {
                UserDefaults.standard.set(value, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        window = nil
        appState = nil
        persistence = nil
    }

    // MARK: - Session counters and accessors

    func testInProgressSessionCountCountsOnlyStreamingStates() {
        appState.sessionStates = [
            "idle": streamState(isStreaming: false),
            "live-a": streamState(isStreaming: true),
            "live-b": streamState(isStreaming: true),
        ]

        XCTAssertEqual(appState.inProgressSessionCount, 2)
    }

    func testUncheckedFinishedSessionCountCountsOnlyUncheckedCompletions() {
        var seen = SessionStreamState()
        seen.hasUncheckedCompletion = false
        var unseen = SessionStreamState()
        unseen.hasUncheckedCompletion = true
        appState.sessionStates = ["seen": seen, "unseen": unseen]

        XCTAssertEqual(appState.uncheckedFinishedSessionCount, 1)
    }

    func testWindowScopedAccessorsUseCurrentSessionState() {
        let sessionId = "thread-1"
        window.currentSessionId = sessionId

        var state = SessionStreamState()
        state.messages = [
            ChatMessage(role: .user, content: "Question"),
            ChatMessage(role: .assistant, content: "Answer"),
        ]
        state.isStreaming = true
        state.isThinking = true
        state.streamingStartDate = Date(timeIntervalSince1970: 42)
        state.activeModelName = "Actual Model"
        state.lastTurnContextUsedPercentage = 72.5
        state.costUsd = 1.25
        state.turns = 3
        state.inputTokens = 100
        state.outputTokens = 200
        state.cacheCreationTokens = 30
        state.cacheReadTokens = 40
        state.durationMs = 5_000
        appState.sessionStates[sessionId] = state

        XCTAssertEqual(appState.messages(in: window).map(\.content), ["Question", "Answer"])
        XCTAssertTrue(appState.isStreaming(in: window))
        XCTAssertTrue(appState.isThinking(in: window))
        XCTAssertEqual(appState.streamingStartDate(in: window), Date(timeIntervalSince1970: 42))
        XCTAssertEqual(appState.activeModelName(in: window), "Actual Model")
        XCTAssertEqual(appState.lastTurnContextUsedPercentage(in: window), 72.5)
        XCTAssertEqual(appState.sessionCostUsd(in: window), 1.25)
        XCTAssertEqual(appState.sessionTurns(in: window), 3)
        XCTAssertEqual(appState.sessionInputTokens(in: window), 100)
        XCTAssertEqual(appState.sessionOutputTokens(in: window), 200)
        XCTAssertEqual(appState.sessionCacheCreationTokens(in: window), 30)
        XCTAssertEqual(appState.sessionCacheReadTokens(in: window), 40)
        XCTAssertEqual(appState.sessionDurationMs(in: window), 5_000)
    }

    func testStreamStateFallsBackToNewSessionKey() {
        let project = makeProject("A")
        window.selectedProject = project

        var state = SessionStreamState()
        state.messages = [ChatMessage(role: .user, content: "Draft thread")]
        appState.sessionStates[window.newSessionKey] = state

        XCTAssertEqual(appState.messages(in: window).map(\.content), ["Draft thread"])
    }

    // MARK: - Task board chat activity

    func testRecentStoriesUsesLatestChildActivityAndMatchesChildKeywords() {
        let projectId = UUID()
        let older = ProjectStory(projectId: projectId, title: "Older", updatedAt: Date(timeIntervalSince1970: 10))
        let newer = ProjectStory(projectId: projectId, title: "Newer", updatedAt: Date(timeIntervalSince1970: 20))
        let child = ProjectTask(
            projectId: projectId,
            storyId: older.id,
            title: "Find this child",
            updatedAt: Date(timeIntervalSince1970: 30)
        )
        appState.taskBoards[projectId] = TaskBoard(stories: [newer, older], tasks: [child])

        XCTAssertEqual(appState.recentStories(for: projectId).map(\.id), [older.id, newer.id])
        XCTAssertEqual(appState.recentStories(for: projectId, keyword: "Find this").map(\.id), [older.id])
    }

    func testIsAgentRunningIsFalseWithoutALinkedThread() {
        let task = ProjectTask(projectId: UUID(), title: "No thread", sessionKey: nil)
        appState.sessionStates = ["sess-1": streamState(isStreaming: true)]

        XCTAssertFalse(appState.isAgentRunning(for: task))
    }

    func testIsAgentRunningFollowsTheLinkedThreadsStreamingState() {
        let task = ProjectTask(projectId: UUID(), title: "Linked", sessionKey: "sess-1")

        XCTAssertFalse(appState.isAgentRunning(for: task), "no state yet means nothing is streaming")

        appState.sessionStates = ["sess-1": streamState(isStreaming: true)]
        XCTAssertTrue(appState.isAgentRunning(for: task))

        appState.sessionStates = ["sess-1": streamState(isStreaming: false)]
        XCTAssertFalse(appState.isAgentRunning(for: task))
    }

    func testIsAgentRunningResolvesARenamedSessionId() {
        // A task dispatched this launch is still linked to the `pending-…` key
        // the stream opened under; the CLI rename lives in the redirect table.
        let task = ProjectTask(projectId: UUID(), title: "Pending link", sessionKey: "pending-1")
        appState.sessionIdRedirect = ["pending-1": "real-1"]
        appState.sessionStates = ["real-1": streamState(isStreaming: true)]

        XCTAssertTrue(appState.isAgentRunning(for: task))
    }

    func testSidebarLinkedTaskLookupPerformance() {
        let projectID = UUID()
        let tasks = (0..<270).map { index in
            ProjectTask(projectId: projectID, title: "Task \(index)", sessionKey: "session-\(index)")
        }
        appState.taskBoards[projectID] = TaskBoard(tasks: tasks)
        let visibleSessions = ["session-269", "session-120", "a", "b", "c", "d"]
        measure {
            for _ in 0..<50 {
                for session in visibleSessions {
                    _ = appState.linkedTask(forSessionId: session, projectId: projectID)
                }
            }
        }
    }

    func testLinkedTaskFindsRenamedThreadOnlyInItsProject() {
        let project = makeProject("Chat")
        let otherProject = makeProject("Other")
        let task = ProjectTask(projectId: project.id, title: "Linked", sessionKey: "pending-1")
        let sourceTask = ProjectTask(projectId: project.id, title: "From chat", sourceSessionKey: "source-1")
        appState.setTaskBoard(TaskBoard(tasks: [task, sourceTask]), for: project.id)
        appState.sessionIdRedirect = ["pending-1": "real-1"]

        XCTAssertEqual(appState.linkedTask(forSessionId: "real-1", projectId: project.id)?.id, task.id)
        XCTAssertEqual(appState.linkedTask(forSessionId: "source-1", projectId: project.id)?.id, sourceTask.id)
        XCTAssertNil(appState.linkedTask(forSessionId: "real-1", projectId: otherProject.id))
        XCTAssertNil(appState.linkedTask(forSessionId: "unlinked", projectId: project.id))
    }

    func testIsAgentRunningForStoryIsTrueWhileAnyChildTaskStreams() {
        let project = makeProject("Board")
        let story = ProjectStory(projectId: project.id, title: "Projects Dashboard")
        let idle = ProjectTask(projectId: project.id, storyId: story.id, title: "Idle", sessionKey: "sess-idle")
        let live = ProjectTask(projectId: project.id, storyId: story.id, title: "Live", sessionKey: "sess-live")
        let other = ProjectTask(projectId: project.id, title: "Unparented", sessionKey: "sess-other")
        let board = TaskBoard(stories: [story], tasks: [idle, live, other])

        appState.sessionStates = [
            "sess-idle": streamState(isStreaming: false),
            "sess-live": streamState(isStreaming: true),
        ]
        XCTAssertTrue(appState.isAgentRunning(forStory: story, in: board))

        appState.sessionStates = [
            "sess-idle": streamState(isStreaming: false),
            "sess-live": streamState(isStreaming: false),
            // A task outside the story must not light the story card up.
            "sess-other": streamState(isStreaming: true),
        ]
        XCTAssertFalse(appState.isAgentRunning(forStory: story, in: board))
    }

    // MARK: - Drafts and queues

    func testDraftKeyIsProjectScopedBeforeSessionExists() {
        let project = makeProject("Project")
        window.selectedProject = project

        XCTAssertEqual(appState.draftKey(for: window), "new:\(project.id.uuidString)")
    }

    func testSaveDraftStoresNonEmptyTextAndRemovesBlankText() {
        window.currentSessionId = "session"
        window.inputText = "  keep me  "

        appState.saveDraft(in: window)
        XCTAssertEqual(window.draftTexts["session"], "  keep me  ")

        window.inputText = " \n\t "
        appState.saveDraft(in: window)
        XCTAssertNil(window.draftTexts["session"])
    }

    func testSaveQueueStoresAndRemovesCurrentQueue() {
        window.currentSessionId = "session"
        window.messageQueue = [QueuedMessage(text: "queued", attachments: [])]

        appState.saveQueue(in: window)
        XCTAssertEqual(window.draftQueues["session"]?.map(\.text), ["queued"])

        window.messageQueue = []
        appState.saveQueue(in: window)
        XCTAssertNil(window.draftQueues["session"])
    }

    func testRenameDraftStateMovesTextAndMergesQueues() {
        let moving = QueuedMessage(text: "moving", attachments: [])
        let existing = QueuedMessage(text: "existing", attachments: [])
        window.draftTexts["old"] = "draft"
        window.draftQueues["old"] = [moving]
        window.draftQueues["new"] = [existing]

        appState.renameDraftState(from: "old", to: "new", in: window)

        XCTAssertNil(window.draftTexts["old"])
        XCTAssertEqual(window.draftTexts["new"], "draft")
        XCTAssertNil(window.draftQueues["old"])
        XCTAssertEqual(window.draftQueues["new"]?.map(\.text), ["existing", "moving"])
    }

    func testResetToNewChatRestoresProjectScopedDraftAndQueue() {
        let project = makeProject("A")
        window.selectedProject = project
        window.currentSessionId = "old"
        let draftKey = "new:\(project.id.uuidString)"
        let stateKey = window.newSessionKey
        window.draftTexts[draftKey] = "draft"
        window.draftQueues[draftKey] = [QueuedMessage(text: "queued", attachments: [])]
        appState.sessionStates[stateKey] = streamState(isStreaming: false)

        appState.resetToNewChat(in: window)

        XCTAssertNil(window.currentSessionId)
        XCTAssertNil(window.sessionModel)
        XCTAssertFalse(window.sessionPlanMode)
        XCTAssertEqual(window.inputText, "draft")
        XCTAssertEqual(window.messageQueue.map(\.text), ["queued"])
        XCTAssertNil(appState.sessionStates[stateKey])
        XCTAssertTrue(window.requestInputFocus)
    }

    // MARK: - Message cleanup and titles

    func testCleanLoadedMessagesDropsEmptyAssistantAndStopsStreaming() {
        let cleaned = appState.cleanLoadedMessages([
            ChatMessage(role: .assistant, content: ""),
            ChatMessage(role: .assistant, content: "done", isStreaming: true),
            ChatMessage(role: .user, content: ""),
        ])

        XCTAssertEqual(cleaned.count, 2)
        XCTAssertEqual(cleaned.map(\.role), [.assistant, .user])
        XCTAssertEqual(cleaned.first?.content, "done")
        XCTAssertFalse(cleaned[0].isStreaming)
    }

    func testLastResponseDatePrefersLastAssistantMessage() {
        let userDate = Date(timeIntervalSince1970: 10)
        let firstAssistantDate = Date(timeIntervalSince1970: 20)
        let lastAssistantDate = Date(timeIntervalSince1970: 30)

        let result = appState.lastResponseDate(from: [
            ChatMessage(role: .user, content: "q", timestamp: userDate),
            ChatMessage(role: .assistant, content: "a1", timestamp: firstAssistantDate),
            ChatMessage(role: .user, content: "follow up", timestamp: Date(timeIntervalSince1970: 40)),
            ChatMessage(role: .assistant, content: "a2", timestamp: lastAssistantDate),
        ])

        XCTAssertEqual(result, lastAssistantDate)
    }

    func testAutoGeneratedTitleDetectionMatchesKnownPlaceholders() {
        XCTAssertTrue(appState.isAutoGeneratedTitle(ChatSession.defaultTitle, firstUserMessage: "Build this"))
        XCTAssertTrue(appState.isAutoGeneratedTitle("Build this", firstUserMessage: "Build this"))
        XCTAssertTrue(appState.isAutoGeneratedTitle("New session", firstUserMessage: "Build this"))
        XCTAssertTrue(appState.isAutoGeneratedTitle("", firstUserMessage: "Build this"))
        XCTAssertFalse(appState.isAutoGeneratedTitle("User Rename", firstUserMessage: "Build this"))
    }

    func testResolveCurrentSessionIdFollowsRedirectChainAndStopsAtCycle() {
        appState.sessionIdRedirect = [
            "pending": "real",
            "real": "compacted",
            "cycle-a": "cycle-b",
            "cycle-b": "cycle-a",
        ]

        XCTAssertEqual(appState.resolveCurrentSessionId("pending"), "compacted")
        XCTAssertEqual(appState.resolveCurrentSessionId("cycle-a"), "cycle-b")
    }

    // MARK: - Model state

    func testSetSessionModelUpdatesWindowStateSessionStateAndProjectDefault() async {
        let project = makeProject("A")
        appState.projects = [project]
        window.selectedProject = project
        window.currentSessionId = "session"

        appState.setSessionModel("gpt-5.4", provider: .codex, in: window)
        try? await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertEqual(window.sessionAgentProvider, .codex)
        XCTAssertEqual(window.sessionModel, "gpt-5.4")
        XCTAssertEqual(appState.sessionStates["session"]?.agentProvider, .codex)
        XCTAssertEqual(appState.sessionStates["session"]?.model, "gpt-5.4")
        XCTAssertNil(appState.sessionStates["session"]?.activeModelName)
        XCTAssertEqual(appState.projects.first?.lastAgentProvider, .codex)
        XCTAssertEqual(appState.projects.first?.lastModel, "gpt-5.4")
        let savedProjectModel = await persistence.savedProjectsSnapshots().last?.first?.lastModel
        XCTAssertEqual(savedProjectModel, "gpt-5.4")
    }

    func testSetSessionEffortPermissionAndPlanModeUpdateCurrentSessionState() {
        window.currentSessionId = "session"

        appState.setSessionEffort("high", in: window)
        appState.setSessionPermissionMode(.auto, in: window)
        appState.toggleSessionPlanMode(in: window)
        appState.toggleSessionPlanMode(in: window)

        XCTAssertEqual(window.sessionEffort, "high")
        XCTAssertEqual(window.sessionPermissionMode, .auto)
        XCTAssertFalse(window.sessionPlanMode)
        XCTAssertEqual(appState.sessionStates["session"]?.effort, "high")
        XCTAssertEqual(appState.sessionStates["session"]?.permissionMode, .auto)
        XCTAssertEqual(appState.sessionStates["session"]?.planMode, false)
    }

    func testDefaultModelSelectionPrefersValidProjectDefault() {
        let project = Project(
            name: "A",
            path: "/tmp/a",
            lastAgentProvider: .codex,
            lastModel: "gpt-5.4"
        )

        let selection = appState.defaultModelSelection(for: project)

        XCTAssertEqual(selection.provider, .codex)
        XCTAssertEqual(selection.model, "gpt-5.4")
    }

    func testDefaultModelSelectionFallsBackWhenProjectDefaultUnavailable() {
        appState.selectedAgentProvider = .claudeCode
        appState.selectedModel = "sonnet"
        let project = Project(
            name: "A",
            path: "/tmp/a",
            lastAgentProvider: .codex,
            lastModel: "not-installed"
        )

        let selection = appState.defaultModelSelection(for: project)

        XCTAssertEqual(selection.provider, .claudeCode)
        XCTAssertEqual(selection.model, "sonnet")
    }

    func testFlowcyCanBeSelectedForChatBeforeItsAccountCatalogLoads() {
        let chatSections = appState.availableAgentModelSections(in: window)
        XCTAssertEqual(chatSections.first { $0.provider == .flowcy }?.models.first?.id, AgentModel.flowcyDefaultID)
        XCTAssertFalse(appState.availableAgentModelSections().contains { $0.provider == .flowcy })

        let project = Project(name: "A", path: "/tmp/a", lastAgentProvider: .flowcy, lastModel: "account-model")
        let selection = appState.defaultModelSelection(for: project)
        XCTAssertEqual(selection.provider, .flowcy)
        XCTAssertEqual(selection.model, "account-model")

        let catalog = [AgentModel(provider: .flowcy, id: "enabled-model", displayName: "Enabled Model")]
        XCTAssertEqual(AppState.resolvedFlowcyModel("account-model", catalog: catalog), "enabled-model")
        XCTAssertEqual(AppState.resolvedFlowcyModel("account-model", catalog: []), AgentModel.flowcyDefaultID)
        XCTAssertEqual(AppState.resolvedFlowcyModel(AgentModel.flowcyDefaultID, catalog: catalog), AgentModel.flowcyDefaultID)
    }

    func testEffectiveModelSelectionHonorsProviderOnlyOverride() {
        appState.selectedAgentProvider = .claudeCode
        appState.selectedModel = "sonnet"
        window.sessionAgentProvider = .codex

        let selection = appState.effectiveModelSelection(in: window)

        XCTAssertEqual(selection.provider, .codex)
        XCTAssertEqual(selection.model, AppState.fallbackCodexModels.first)
    }

    func testACPModelDisplayResolvesClientAndModelOptionNames() {
        appState.acpClients = [
            ACPClientSpec(
                id: "client",
                displayName: "Gemini CLI",
                launch: .custom(command: "gemini", args: [], env: [:]),
                modelOptions: [
                    ACPModelOption(value: "pro", name: "Google/Gemini Pro"),
                ]
            ),
        ]

        XCTAssertEqual(AppState.splitACPModelKey("client::pro")?.clientId, "client")
        XCTAssertEqual(AppState.splitACPModelKey("client::pro")?.model, "pro")
        XCTAssertEqual(appState.acpSelectionParts(for: "client::pro")?.clientId, "client")
        XCTAssertEqual(appState.modelDisplayLabel("client::pro", provider: .acp), "Gemini CLI · Google · Gemini Pro")
    }

    func testACPModelSectionsIncludeEnabledClientsAndSkipDisabledClients() {
        appState.acpClients = [
            ACPClientSpec(
                id: "enabled",
                displayName: "Enabled",
                enabled: true,
                launch: .custom(command: "enabled", args: [], env: [:]),
                models: ["model-a"]
            ),
            ACPClientSpec(
                id: "disabled",
                displayName: "Disabled",
                enabled: false,
                launch: .custom(command: "disabled", args: [], env: [:]),
                models: ["model-b"]
            ),
        ]

        let acpSections = appState.availableAgentModelSections().filter { $0.provider == .acp }

        XCTAssertEqual(acpSections.map(\.id), ["acp:enabled"])
        XCTAssertEqual(acpSections.first?.models.map(\.id), ["enabled::model-a"])
    }

    func testPullRequestModelRestoresFromWorkspaceSettings() throws {
        let defaults = appState.workspaceDefaults
        let key = "pullRequestModelKey"
        let previousValue = defaults.string(for: key)
        defer { defaults.set(previousValue, for: key) }

        let sections = appState.pullRequestModelSections()
        XCTAssertTrue(sections.contains { $0.provider == .claudeCode && !$0.models.isEmpty })
        let codex = try XCTUnwrap(sections.first { $0.provider == .codex }?.models.first)
        appState.rememberPullRequestModel(codex)

        let restored = AppState(persistence: persistence, startBackgroundServices: false)
        XCTAssertEqual(defaults.string(for: key), codex.key)
        XCTAssertEqual(restored.rememberedPullRequestModel?.key, codex.key)

        restored.rememberPullRequestModel(nil)
        XCTAssertEqual(defaults.string(for: key), "")
        XCTAssertNil(restored.rememberedPullRequestModel)
    }

    func testDesktopPullRequestMenuPresentsModelSelectionInOriginatingWindow() throws {
        let project = Project(name: "Example", path: "/tmp/example", gitHubRepo: "example/repository")
        appState.projects = [project]
        let otherWindow = WindowState()
        let handler = appState.desktopMenuActionHandler(navigatingIn: window)

        handler.perform(.command(MenuActionCommand(kind: .projectCreatePullRequest, projectId: project.id, branch: "feature")))

        let request = try XCTUnwrap(appState.projectPullRequestRequests[window.id])
        XCTAssertEqual(request.project.id, project.id)
        XCTAssertEqual(request.branch, "feature")
        XCTAssertNil(appState.projectPullRequestRequests[otherWindow.id])
    }

    func testACPModelSectionsSeparateSubscriptionProvidersWithoutChangingSelectionKeys() {
        appState.acpClients = [ACPClientSpec(
            id: "opencode", displayName: "OpenCode",
            launch: .custom(command: "opencode", args: [], env: [:]),
            modelOptions: [
                ACPModelOption(value: "opencode-go/glm-5", name: "GLM-5", groupId: "opencode-go", groupName: "OpenCode Go"),
                ACPModelOption(value: "opencode/glm-5", name: "GLM-5", groupId: "opencode", groupName: "OpenCode Zen"),
                ACPModelOption(value: "anthropic/sonnet", name: "Sonnet", groupId: "anthropic", groupName: "Anthropic"),
            ]
        )]

        let sections = appState.availableAgentModelSections()
        XCTAssertTrue(sections.contains { $0.provider == .claudeCode })
        XCTAssertTrue(sections.contains { $0.provider == .codex })
        let acp = sections.filter { $0.provider == .acp }
        XCTAssertEqual(acp.map(\.title), ["OpenCode · OpenCode Go", "OpenCode · OpenCode Zen", "OpenCode · Anthropic"])
        XCTAssertEqual(acp.flatMap(\.models).map(\.id), ["opencode::opencode-go/glm-5", "opencode::opencode/glm-5", "opencode::anthropic/sonnet"])
        XCTAssertEqual(Set(acp.map(\.id)).count, 3)
        XCTAssertEqual(appState.modelDisplayLabel("opencode::opencode-go/glm-5", provider: .acp), "OpenCode · OpenCode Go · GLM-5")
        XCTAssertEqual(appState.modelDisplayLabel("opencode::opencode/glm-5", provider: .acp), "OpenCode · OpenCode Zen · GLM-5")
    }

    func testACPModelGroupsRecoverOlderCachedProviderNamesAndOpenCodeIDs() {
        XCTAssertEqual(AppState.acpModelGroup(ACPModelOption(value: "opencode-go/glm-5", name: "OpenCode Go/GLM-5"))?.title, "OpenCode Go")
        XCTAssertEqual(AppState.acpModelGroup(ACPModelOption(value: "opencode/glm-5", name: "GLM-5"))?.title, "OpenCode Zen")
        XCTAssertEqual(AppState.acpModelGroup(ACPModelOption(value: "opencode-go/glm-5", name: "GLM-5"))?.title, "OpenCode Go")
        XCTAssertNil(AppState.acpModelGroup(ACPModelOption(value: "pro", name: "Gemini Pro")))
    }

    func testACPExactVersionUsesPackageInsteadOfCurrentRegistryBinary() async throws {
        let agent = try JSONDecoder().decode(ACPRegistryAgent.self, from: Data(#"""
        {
          "id": "example", "name": "Example", "version": "2.0.0", "description": "Example",
          "distribution": {
            "npx": {"package": "@example/agent@2.0.0"},
            "binary": {"darwin-aarch64": {"archive": "https://example.com/agent-2.0.0.zip", "cmd": "agent"}}
          }
        }
        """#.utf8))

        let launch = try await appState.resolveLaunch(for: agent, version: "1.2.3")
        guard case .npx(let package, _, _) = launch else {
            return XCTFail("Expected the exact package release")
        }
        XCTAssertEqual(package, "@example/agent@1.2.3")
    }

    func testACPBinaryOnlyClientRejectsUnavailableExactVersion() async throws {
        let agent = try JSONDecoder().decode(ACPRegistryAgent.self, from: Data(#"""
        {
          "id": "example", "name": "Example", "version": "2.0.0", "description": "Example",
          "distribution": {
            "binary": {"darwin-aarch64": {"archive": "https://example.com/agent-2.0.0.zip", "cmd": "agent"}}
          }
        }
        """#.utf8))

        do {
            _ = try await appState.resolveLaunch(for: agent, version: "1.2.3")
            XCTFail("Expected an unavailable version error")
        } catch ACPInstallError.historicalBinaryUnavailable(let version) {
            XCTAssertEqual(version, "1.2.3")
        }
    }

    func testMemoryMaxContextItemsClampsToSupportedRange() {
        appState.memoryMaxContextItems = 0
        XCTAssertEqual(appState.memoryMaxContextItems, 1)

        appState.memoryMaxContextItems = 99
        XCTAssertEqual(appState.memoryMaxContextItems, 12)

        appState.memoryMaxContextItems = 7
        XCTAssertEqual(appState.memoryMaxContextItems, 7)
    }

    // MARK: - Helpers

    func makeProject(_ name: String) -> Project {
        Project(name: name, path: "/tmp/\(name.lowercased())", gitHubRepo: nil)
    }

    private func streamState(isStreaming: Bool) -> SessionStreamState {
        var state = SessionStreamState()
        state.isStreaming = isStreaming
        return state
    }
}
