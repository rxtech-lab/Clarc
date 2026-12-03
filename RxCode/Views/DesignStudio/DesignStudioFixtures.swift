#if DEBUG
import RxCodeCore
import Foundation

/// Exercises the normal window, progress, persistence and approval paths with a repeatable simulator clock.
actor FixtureDesignSimulator: DesignSimulatorServing {
    private var booted = false
    private var first: DesignVersion?
    private var screenID = ""
    func devices() -> [DesignSimulatorDevice] { [.init(id: "fixture-phone", name: "Fixture iPhone", runtime: "26.0", booted: booted, supported: true)] }
    func open(_ device: DesignSimulatorDevice) {}
    func boot(_ device: DesignSimulatorDevice) async throws { try await Task.sleep(for: .seconds(2)); booted = true }

    func load(_ version: DesignVersion, on device: DesignSimulatorDevice,
              status: @Sendable (DesignSimulatorStatus) async -> Void) async throws -> DesignSimulatorSession.Connection {
        await status(.installingPlayer)
        try await Task.sleep(for: .seconds(1.8))
        await status(.loading(version.number))
        try await Task.sleep(for: .seconds(1.8))
        let displayed = first ?? version
        first = displayed
        screenID = displayed.mock.startScreenID
        return .init(deviceID: device.id, request: .init(plan: displayed.planID, version: displayed.id), documents: .temporaryDirectory)
    }

    func display(_ connection: DesignSimulatorSession.Connection) -> DesignPlayerRequest.Display {
        .init(loaded: connection.request, screenID: screenID)
    }

    func show(_ id: String, in connection: DesignSimulatorSession.Connection) { screenID = id }
}

extension AppState {
    func seedDesignStudioUITestIfRequested() async throws {
        let env = ProcessInfo.processInfo.environment
        guard AppSupport.isUnitTesting, env["RXCODE_UI_TESTING"] == "1", env["RXCODE_APP_SUPPORT_DIR"] != nil,
              let path = env["RXCODE_DESIGN_FIXTURE"], let rawID = env["RXCODE_DESIGN_PLAN"], let id = UUID(uuidString: rawID),
              threadStore.fetch(id: id.uuidString) == nil else { return }
        let mock = try DesignMock.load(Data(contentsOf: URL(fileURLWithPath: path)))
        let model = AgentModel(provider: .codex, id: "fixture", displayName: "Fixture")
        var plan = CodingPlan(id: id, goal: mock.title, source: "", configuration: .init(planner: model, reviewers: []))
        plan.finish(.draft, text: "## Library\n\nBrowse saved books and edit reading preferences.")
        plan.finish(.reconcile, text: "## Library\n\nBrowse saved books and edit reading preferences.")
        let session = ChatSession(id: id.uuidString, projectId: Project.globalChatID, title: mock.title,
                                  messages: [.init(role: .user, content: mock.title)], agentProvider: .codex,
                                  origin: .legacyRxCode, threadLabel: ChatSession.codingPlanLabel)
        try await persistence.saveSession(session)
        threadStore.upsert(session.summary)
        try threadStore.saveCodingPlan(plan)
        try threadStore.saveDesignVersion(mock, planID: id)
        if env["RXCODE_DESIGN_TWO_VERSIONS"] == "1" { try threadStore.saveDesignVersion(mock, planID: id) }
    }
}
#endif

