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
        screenID = displayed.mock?.startScreenID ?? ""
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
              let rawID = env["RXCODE_DESIGN_PLAN"], let id = UUID(uuidString: rawID),
              threadStore.fetch(id: id.uuidString) == nil else { return }

        if let projectID = env["RXCODE_INTERRUPTED_PLAN_PROJECT"].flatMap(UUID.init(uuidString:)) {
            let model = AgentModel(provider: .codex, id: "fixture", displayName: "Fixture")
            let config = CodingPlan.Configuration(planner: model, reviewers: [
                .init(model: model, prompt: "Review storage"), .init(model: model, prompt: "Check recovery")
            ])
            var plan = CodingPlan(id: id, goal: "Plan backups", source: "", configuration: config)
            plan.finish(.draft, text: "## Backups\n\nSave the file.")
            plan.finish(.moderate, text: "Check for interrupted writes.")
            plan.finish(.review(0), text: "Protect the previous copy.\n```suggestion\nSave the file.\n---\nWrite atomically.\n```")
            plan.lastError = "Reviewer disconnected."
            // Legacy project switches could save the goal without the sidebar label.
            var session = ChatSession(id: id.uuidString, projectId: projectID, title: plan.goal,
                                      messages: [.init(role: .user, content: plan.goal)], isPinned: true,
                                      agentProvider: .codex, origin: .legacyRxCode)
            try await persistence.saveSession(session)
            session.threadLabel = ChatSession.codingPlanLabel
            threadStore.upsert(session.summary)
            try threadStore.saveCodingPlan(plan)
            return
        }

        // Optional empty plan fixture (with a design-studio block and no platform chosen) for platform-picker UI tests.
        if env["RXCODE_DESIGN_EMPTY_PLAN"] == "1" {
            let model = AgentModel(provider: .codex, id: "fixture", displayName: "Fixture")
            var plan = CodingPlan(id: id, goal: "Design Picker Fixture", source: "", configuration: .init(planner: model, reviewers: []))
            let markdown = "## Landing Experience\n\n" + PlanVisualBlock.Kind.designStudio.fenced("Show a clean two-page marketing site.")
            plan.finish(.draft, text: markdown)
            plan.finish(.reconcile, text: markdown)
            let session = ChatSession(id: id.uuidString, projectId: Project.globalChatID, title: "Design Picker Fixture",
                                      messages: [.init(role: .user, content: "Design Picker Fixture")], agentProvider: .codex,
                                      origin: .legacyRxCode, threadLabel: ChatSession.codingPlanLabel)
            try await persistence.saveSession(session)
            threadStore.upsert(session.summary)
            try threadStore.saveCodingPlan(plan)
            return
        }

        // Optional pre-seeded Web design plan fixture for Web studio UI tests.
        if env["RXCODE_DESIGN_WEB_FIXTURE"] == "1" {
            let model = AgentModel(provider: .codex, id: "fixture", displayName: "Fixture")
            var plan = CodingPlan(id: id, goal: "Web Studio Fixture", source: "", configuration: .init(planner: model, reviewers: []))
            plan.designPlatform = .web
            plan.designChat = [
                .init(isUser: true, text: "Use the existing website as the starting point."),
                .init(isUser: false, text: "The home page is ready for feedback.", toolCalls: [
                    ToolCall(id: "fixture-read", name: "Read", input: ["file_path": .string("website/app/page.tsx")], result: "Home page")
                ])
            ]
            let markdown = "## Web Fixture\n\n" + PlanVisualBlock.Kind.designStudio.fenced("Two-page website preview.")
            plan.finish(.draft, text: markdown)
            plan.finish(.reconcile, text: markdown)
            let session = ChatSession(id: id.uuidString, projectId: Project.globalChatID, title: "Web Studio Fixture",
                                      messages: [.init(role: .user, content: "Web Studio Fixture")], agentProvider: .codex,
                                      origin: .legacyRxCode, threadLabel: ChatSession.codingPlanLabel)
            try await persistence.saveSession(session)
            threadStore.upsert(session.summary)
            try threadStore.saveCodingPlan(plan)

            let templateDir = try WebDesignTemplate.resolveDirectory()
            let versionID = UUID()
            let dest = WebDesignStorage.publishedVersionDirectory(baseURL: threadStore.storageRootURL, planID: id, versionID: versionID)
                .appending(path: "source", directoryHint: .isDirectory)
            try WebDesignFingerprints.copyCleanSource(from: templateDir, to: dest)
            let fingerprints = try WebDesignFingerprints.compute(in: dest)
            let deps = WebDesignFingerprints.parseLockedDependencies(in: dest)
            let metadata = WebDesignVersionMetadata(
                title: "Web Fixture Site",
                entryRoute: "/",
                routes: [WebDesignRoute(name: "Home", path: "/")],
                sourceFolderPath: dest.path,
                snapshotPath: nil,
                fileFingerprints: fingerprints,
                dependencyVersions: deps,
                verifiedNodeVersion: "v22.19.0",
                routeElementIDs: ["/": ["home-title", "starter-increment-button"]],
                elementLabels: ["home-title": "Untitled Web Design", "starter-increment-button": "Increment Counter"]
            )
            try threadStore.saveWebDesignVersion(id: versionID, metadata: metadata, planID: id)
            return
        }

        guard let path = env["RXCODE_DESIGN_FIXTURE"] else { return }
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
