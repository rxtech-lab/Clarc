import XCTest
import RxAgentClients
import RxCodeCore
@testable import RxCode

@MainActor
final class ProjectEffortTests: XCTestCase {
    private var persistence: MockAppStatePersistence!
    private var appState: AppState!
    private var window: WindowState!
    private var workspaceDefaults: WorkspaceDefaults!

    override func setUp() async throws {
        workspaceDefaults = WorkspaceDefaults(workspaceID: UUID().uuidString)
        persistence = MockAppStatePersistence()
        appState = makeAppState()
        appState.selectedAgentProvider = .codex
        appState.selectedModel = "gpt-5.4"
        appState.codexLevelsByModel = [
            "gpt-5.4": .levels(["low", "medium", "high", "xhigh"]),
            "gpt-5.4-mini": .levels(["low", "medium", "high"]),
        ]
        window = WindowState()
    }

    override func tearDown() async throws {
        await appState.projectChatPreferencesSaveTask?.value
        for key in UserDefaults.standard.dictionaryRepresentation().keys
            where key.hasPrefix(workspaceDefaults.key("")) {
            UserDefaults.standard.removeObject(forKey: key)
        }
        window = nil
        appState = nil
        persistence = nil
    }

    func testEffortSelectionIsRememberedPerProjectAndModel() async throws {
        let first = makeProject("First")
        let second = makeProject("Second")
        appState.projects = [first, second]

        appState.selectProject(first, in: window)
        appState.setSessionEffort("high", in: window)
        appState.setSessionModel("gpt-5.4-mini", provider: .codex, in: window)
        XCTAssertNil(effort, "A model starts with Default even if it supports the previous model's level")
        appState.setSessionEffort("low", in: window)
        appState.setSessionModel("gpt-5.4", provider: .codex, in: window)
        XCTAssertEqual(effort, "high")

        appState.selectProject(second, in: window)
        XCTAssertNil(effort)
        appState.setSessionEffort("medium", in: window)
        appState.selectProject(first, in: window)
        XCTAssertEqual(effort, "high")
        appState.setSessionModel("gpt-5.4-mini", provider: .codex, in: window)
        appState.startNewChat(in: window)
        XCTAssertEqual(effort, "low")

        await appState.projectChatPreferencesSaveTask?.value
        let saved = await persistence.loadProjects()
        let data = try JSONEncoder().encode(saved)
        let reopened = makeAppState()
        reopened.projects = try JSONDecoder().decode([Project].self, from: data)
        let reopenedWindow = WindowState()
        reopened.selectProject(try XCTUnwrap(reopened.projects.first), in: reopenedWindow)
        XCTAssertEqual(reopened.effectiveSessionEffort(in: reopenedWindow), "low")
        reopened.setSessionModel("gpt-5.4", provider: .codex, in: reopenedWindow)
        XCTAssertEqual(reopened.effectiveSessionEffort(in: reopenedWindow), "high")
        reopened.selectProject(try XCTUnwrap(reopened.projects.last), in: reopenedWindow)
        XCTAssertEqual(reopened.effectiveSessionEffort(in: reopenedWindow), "medium")
        await reopened.projectChatPreferencesSaveTask?.value
    }

    func testDefaultClearsOnlyTheCurrentModelsSelection() async {
        let project = makeProject("Project")
        appState.projects = [project]
        appState.selectProject(project, in: window)
        appState.setSessionEffort("high", in: window)
        appState.setSessionModel("gpt-5.4-mini", provider: .codex, in: window)
        appState.setSessionEffort("low", in: window)

        let handled = await appState.handleNativeSlashCommand("/effort auto", in: window)
        XCTAssertTrue(handled)
        XCTAssertNil(effort)
        appState.startNewChat(in: window)
        XCTAssertNil(effort)
        appState.setSessionModel("gpt-5.4", provider: .codex, in: window)
        XCTAssertEqual(effort, "high")
    }

    func testUnavailableLevelIsRetainedForItsModel() {
        let project = makeProject("Project")
        appState.projects = [project]
        appState.selectProject(project, in: window)
        appState.setSessionEffort("xhigh", in: window)

        appState.codexLevelsByModel["gpt-5.4"] = .levels(["high"])
        XCTAssertNil(effort)
        appState.codexLevelsByModel["gpt-5.4"] = .levels(["high", "xhigh"])
        XCTAssertEqual(effort, "xhigh")
    }

    func testIdenticalModelIDsHaveSeparatePreferencesAcrossProviders() {
        let project = makeProject("Project")
        appState.projects = [project]
        appState.selectProject(project, in: window)
        appState.setSessionEffort("high", in: window)

        appState.setSessionModel("gpt-5.4", provider: .claudeCode, in: window)
        XCTAssertNil(effort)
        appState.setSessionEffort("low", in: window)
        appState.setSessionModel("gpt-5.4", provider: .codex, in: window)
        XCTAssertEqual(effort, "high")
        appState.setSessionModel("gpt-5.4", provider: .claudeCode, in: window)
        XCTAssertEqual(effort, "low")
    }

    func testModelSwitchInExistingChatPersistsDefaultInsteadOfThePreviousLevel() async throws {
        let project = makeProject("Project")
        appState.projects = [project]
        appState.selectProject(project, in: window)
        appState.setSessionEffort("high", in: window)
        let messages = [ChatMessage(role: .user, content: "Previous prompt")]
        let session = ChatSession(
            id: UUID().uuidString, projectId: project.id, title: "Existing chat", messages: messages,
            agentProvider: .codex, model: "gpt-5.4", effort: "medium", origin: .codexAppServer
        )
        appState.allSessionSummaries = [session.summary]
        appState.switchToSession(session, messages: messages, in: window)
        appState.setSessionModel("gpt-5.4", provider: .codex, in: window)
        XCTAssertEqual(effort, "medium")

        appState.setSessionModel("gpt-5.4-mini", provider: .codex, in: window)
        appState.switchToSession(session, messages: messages, in: window)
        XCTAssertNil(effort)
        await appState.saveCurrentSession(in: window)
        let savedSessions = await persistence.savedSessions()
        let saved = try XCTUnwrap(savedSessions.last?.session)
        XCTAssertEqual(saved.model, "gpt-5.4-mini")
        XCTAssertNil(saved.effort)
        appState.setSessionModel("gpt-5.4", provider: .codex, in: window)
        XCTAssertEqual(effort, "high")
    }

    func testLegacyProjectEffortIsMigratedToOneModel() async throws {
        let recorded = Project(name: "Recorded", path: "/tmp/recorded",
                               lastAgentProvider: .codex, lastModel: "gpt-5.4-mini", lastEffort: "low")
        let implicit = Project(name: "Implicit", path: "/tmp/implicit", lastEffort: "high")
        let legacy = try JSONDecoder().decode([Project].self, from: JSONEncoder().encode([recorded, implicit]))
        try await persistence.saveProjects(legacy)
        appState.projects = await appState.loadDeduplicatedProjects()
        let migrated = await persistence.loadProjects()
        XCTAssertEqual(migrated.count, 2)
        XCTAssertTrue(migrated.allSatisfy { $0.lastEffort == nil })

        appState.selectProject(recorded, in: window)
        XCTAssertEqual(effort, "low")
        appState.setSessionModel("gpt-5.4", provider: .codex, in: window)
        XCTAssertNil(effort)
        appState.selectProject(implicit, in: window)
        XCTAssertEqual(effort, "high")
        appState.selectedModel = "gpt-5.4-mini"
        XCTAssertNil(effort)
        appState.selectedModel = "gpt-5.4"
        XCTAssertEqual(effort, "high")
    }

    func testComposerSendsRememberedLevelOrSettingsDefaultForItsModel() async throws {
        let project = makeProject("Project")
        appState.projects = [project]
        appState.selectProject(project, in: window)
        appState.selectedEffort = "medium"
        appState.memoryEnabled = false
        let backend = MockAgentBackend(provider: .codex)
        appState.agentBackendOverrides[.codex] = backend

        let handled = await appState.handleNativeSlashCommand("/effort high", in: window)
        XCTAssertTrue(handled)
        try await sendMessage("Use remembered effort")
        appState.startNewChat(in: window)
        appState.setSessionModel("gpt-5.4-mini", provider: .codex, in: window)
        try await sendMessage("Use Settings effort")

        let requests = await backend.receivedRequests
        XCTAssertEqual(requests.map(\.model), ["gpt-5.4", "gpt-5.4-mini"])
        XCTAssertEqual(requests.map(\.effort), ["high", "medium"])
    }

    func testCardEffortValidatesTheModelAndPreservesConcurrentEdits() throws {
        let project = makeProject("Board")
        appState.projects = [project]
        let task = ProjectTask(projectId: project.id, title: "Task",
                               agent: TaskAgentConfig(provider: .codex, model: "gpt-5.4-mini"))
        var edited = task
        edited.title = "Renamed while the picker was open"
        edited.agent.planMode = true
        appState.taskBoards[project.id] = TaskBoard(tasks: [edited])

        XCTAssertFalse(appState.updateTaskEffort("xhigh", for: task))
        XCTAssertTrue(appState.updateTaskEffort("high", for: task))
        let saved = try XCTUnwrap(appState.task(id: task.id))
        XCTAssertEqual(saved.title, edited.title)
        XCTAssertTrue(saved.agent.planMode)
        XCTAssertEqual(saved.agent.effort, "high")
        XCTAssertFalse(appState.updateTaskEffort("low", for: task), "An older picker cannot overwrite a newer choice")

        appState.dispatchingTaskIds.insert(task.id)
        XCTAssertFalse(appState.updateTaskEffort(nil, for: saved))
        appState.dispatchingTaskIds.remove(task.id)
        XCTAssertTrue(appState.updateTaskEffort(nil, for: saved))
        XCTAssertNil(appState.task(id: task.id)?.agent.effort)
    }

    func testTaskRunUsesTheCardEffortAndReturnsToSettingsAfterReset() async throws {
        let project = makeProject("Board")
        appState.projects = [project]
        appState.selectProject(project, in: window)
        appState.setSessionEffort("low", in: window)
        appState.selectedEffort = "medium"
        appState.memoryEnabled = false
        let backend = MockAgentBackend(provider: .codex)
        appState.agentBackendOverrides[.codex] = backend
        let task = ProjectTask(projectId: project.id, title: "Run", status: .inProgress,
                               agent: TaskAgentConfig(provider: .codex, model: "gpt-5.4"))
        // A completion-check thread would send an independent request to the same mock backend.
        let runColumn = TaskColumn(id: .inProgress, name: "In Progress", triggersChat: true)
        appState.taskBoards[project.id] = TaskBoard(tasks: [task], columns: [runColumn])

        for level: String? in ["xhigh", nil] {
            let current = try XCTUnwrap(appState.task(id: task.id))
            XCTAssertTrue(appState.updateTaskEffort(level, for: current))
            await appState.startTask(current)
            let sessionID = try XCTUnwrap(appState.task(id: task.id)?.sessionKey)
            let streamID = try XCTUnwrap(appState.stateForSession(sessionID).activeStreamId)
            let completion = await appState.awaitStreamCompletion(streamId: streamID, timeout: 10, acceptsPartial: false)
            XCTAssertNotNil(completion)
            XCTAssertNil(completion?.error)
        }
        let requests = await backend.receivedRequests
        XCTAssertEqual(requests.map(\.effort), ["xhigh", "medium"])
        XCTAssertEqual(effort, "low")
    }

    func testGlobalChatKeepsItsOwnModelPreferencesAcrossLaunches() {
        let project = makeProject("Project")
        appState.projects = [project]
        appState.selectProject(project, in: window)
        appState.setSessionEffort("high", in: window)
        window.isInitialized = true
        appState.openWorkspaceConversations(in: window)
        XCTAssertNil(effort)
        appState.setSessionEffort("low", in: window)

        let reopened = makeAppState()
        let reopenedWindow = WindowState()
        reopenedWindow.isInitialized = true
        reopened.openWorkspaceConversations(in: reopenedWindow)
        XCTAssertEqual(reopened.effectiveSessionEffort(in: reopenedWindow), "low")
        appState.selectProject(project, in: window)
        XCTAssertEqual(effort, "high")
    }

    func testAntigravityAndACPThinkingLevelStoresWithModelAcrossSwitchesAndRelaunch() async throws {
        let opencode = ACPClientSpec(
            id: "opencode",
            registryId: "opencode",
            displayName: "OpenCode",
            launch: .binary(path: "/usr/local/bin/opencode", args: ["acp"], env: [:]),
            models: ["sonnet"]
        )
        let installation = AntigravityInstallation(
            kind: .officialCLI,
            executablePath: "/usr/local/bin/agy",
            arguments: [],
            version: "1.5.29",
            source: .localBin
        )
        let account = AntigravityAccountStatus(state: .googleOAuth, accountEmail: "user@example.com")
        let agyModels = [
            AgentModel(provider: .antigravity, id: "gemini-2.5-pro", displayName: "Gemini 2.5 Pro", description: "Google Antigravity"),
            AgentModel(provider: .antigravity, id: "gemini-2.5-flash", displayName: "Gemini 2.5 Flash", description: "Google Antigravity"),
        ]
        let agyLevels: [String: [ReasoningLevel]] = [
            "gemini-2.5-pro": .levels(["low", "medium", "high"]),
            "gemini-2.5-flash": .levels(["low", "medium"]),
        ]
        appState.antigravityInstallation = installation
        appState.antigravityAccountStatus = account
        appState.antigravityModels = agyModels
        appState.antigravityLevelsByModel = agyLevels
        appState.acpClients = [opencode]
        appState.recordACPThinkingLevels(.levels(["quick", "deep"]), clientId: "opencode", model: "sonnet")

        let project = makeProject("AntigravityProject")
        appState.projects = [project]
        appState.selectProject(project, in: window)

        appState.setSessionModel("gemini-2.5-pro", provider: .antigravity, in: window)
        appState.setSessionEffort("high", in: window)
        XCTAssertEqual(effort, "high")

        appState.setSessionModel("gemini-2.5-flash", provider: .antigravity, in: window)
        XCTAssertNil(effort)
        appState.setSessionEffort("low", in: window)

        appState.setSessionModel("opencode::sonnet", provider: .acp, in: window)
        XCTAssertNil(effort)
        appState.setSessionEffort("deep", in: window)

        appState.setSessionModel("gemini-2.5-pro", provider: .antigravity, in: window)
        XCTAssertEqual(effort, "high")

        await appState.projectChatPreferencesSaveTask?.value
        await appState.acpClientsSaveTask?.value

        let savedProjects = await persistence.loadProjects()
        let savedProjectsData = try JSONEncoder().encode(savedProjects)
        let reopened = makeAppState()
        reopened.antigravityInstallation = installation
        reopened.antigravityAccountStatus = account
        reopened.antigravityModels = agyModels
        reopened.antigravityLevelsByModel = agyLevels
        reopened.projects = try JSONDecoder().decode([Project].self, from: savedProjectsData)
        await reopened.loadACPClientsFromDisk()

        let reopenedWindow = WindowState()
        reopened.selectProject(try XCTUnwrap(reopened.projects.first), in: reopenedWindow)
        XCTAssertEqual(reopened.effectiveModelSelection(in: reopenedWindow).provider, .antigravity)
        XCTAssertEqual(reopened.effectiveModelSelection(in: reopenedWindow).model, "gemini-2.5-pro")
        XCTAssertEqual(reopened.reasoningLevels(for: .antigravity, model: "gemini-2.5-pro").map(\.id), ["low", "medium", "high"])
        XCTAssertEqual(reopened.effectiveSessionEffort(in: reopenedWindow), "high")

        reopened.setSessionModel("gemini-2.5-flash", provider: .antigravity, in: reopenedWindow)
        XCTAssertEqual(reopened.effectiveSessionEffort(in: reopenedWindow), "low")

        reopened.setSessionModel("opencode::sonnet", provider: .acp, in: reopenedWindow)
        XCTAssertEqual(reopened.effectiveSessionEffort(in: reopenedWindow), "deep")
        await reopened.projectChatPreferencesSaveTask?.value
    }

    func testACPBareAndCompositeModelKeysShareRememberedEffort() {
        let antigravity = ACPClientSpec(
            id: "antigravity",
            registryId: "antigravity",
            displayName: "Google Antigravity",
            launch: .binary(path: "/usr/local/bin/agy", args: ["acp"], env: [:]),
            models: []
        )
        appState.acpClients = [antigravity]
        appState.recordACPThinkingLevels(.levels(["low", "high"]), clientId: "antigravity", model: "")

        let project = makeProject("DefaultACP")
        appState.projects = [project]
        appState.selectProject(project, in: window)

        appState.setSessionModel("antigravity::", provider: .acp, in: window)
        appState.setSessionEffort("high", in: window)
        XCTAssertEqual(effort, "high")

        appState.setSessionModel("antigravity", provider: .acp, in: window)
        XCTAssertEqual(effort, "high")
    }

    private var effort: String? { appState.effectiveSessionEffort(in: window) }

    private func makeAppState() -> AppState {
        let state = AppState(persistence: persistence, startBackgroundServices: false)
        state.workspaceDefaults = workspaceDefaults
        state.loadWorkspaceSettings()
        return state
    }

    private func makeProject(_ name: String) -> Project {
        Project(name: name, path: "/tmp/\(name.lowercased())")
    }

    private func sendMessage(_ text: String) async throws {
        window.inputText = text
        await appState.send(in: window)
        let sessionId = try XCTUnwrap(window.currentSessionId)
        let streamId = try XCTUnwrap(appState.stateForSession(sessionId).activeStreamId)
        let completion = await appState.awaitStreamCompletion(streamId: streamId, timeout: 10, acceptsPartial: false)
        XCTAssertNotNil(completion)
        XCTAssertNil(completion?.error)
    }
}
