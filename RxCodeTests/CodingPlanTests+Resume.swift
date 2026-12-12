import XCTest
import RxCodeCore
@testable import RxCode

extension CodingPlanTests {
    func testProjectPlanRestoresInterruptedReviewBeforeLoadingGoalTranscript() async throws {
        let config = CodingPlan.Configuration(planner: planner, reviewers: [.init(model: reviewer, prompt: "Check backups")])
        var plan = CodingPlan(id: UUID(), goal: "Plan backups", source: "", configuration: config)
        plan.finish(.draft, text: "Save a backup.")
        plan.finish(.moderate, text: "Review the backup.")
        plan.lastError = "Reviewer disconnected."
        var session = ChatSession(id: plan.id.uuidString, projectId: project.id, title: plan.goal,
                                  messages: [.init(role: .user, content: plan.goal)], isPinned: true,
                                  agentProvider: .codex, origin: .legacyRxCode)
        await persistence.stubFullSession(session)
        session.threadLabel = ChatSession.codingPlanLabel
        state.threadStore.upsert(session.summary)
        try state.threadStore.saveCodingPlan(plan)
        state.allSessionSummaries = [session.summary]
        window.isInitialized = true

        state.selectSession(id: session.id, in: window)

        XCTAssertEqual(window.currentSessionId, session.id)
        XCTAssertFalse(window.showsWorkspaceConversation)
        XCTAssertNil(window.conversationOpening)
        let room = try XCTUnwrap(state.codingPlanRooms[plan.id])
        XCTAssertEqual(room.plan.nextStep, .review(0))
        XCTAssertEqual(room.plan.lastError, plan.lastError)
        XCTAssertNil(room.runID)
        XCTAssertEqual(state.sessionStates[session.id]?.isLoadingFromDisk, false)
        let loaded = await persistence.beganLoadingSession(session.id)
        XCTAssertFalse(loaded)
    }

    func testOpenSavedPlanWithoutChatTranscript() throws {
        var plan = CodingPlan(id: UUID(), goal: "Plan backups", source: "",
                              configuration: .init(planner: planner, reviewers: []))
        plan.finish(.draft, text: "Save a backup.")
        plan.finish(.reconcile, text: "Save and verify a backup.")
        let session = ChatSession(id: plan.id.uuidString, projectId: project.id, title: plan.goal, messages: [],
                                  agentProvider: .codex, origin: .legacyRxCode, threadLabel: ChatSession.codingPlanLabel)
        state.threadStore.upsert(session.summary)
        try state.threadStore.saveCodingPlan(plan)
        state.allSessionSummaries = [session.summary]
        window.isInitialized = true

        state.selectSession(id: session.id, inAgents: true, in: window)

        XCTAssertEqual(window.currentSessionId, session.id)
        XCTAssertTrue(window.showsWorkspaceConversation)
        XCTAssertNil(window.conversationOpening)
        let room = try XCTUnwrap(state.codingPlanRoom(for: session.id))
        XCTAssertEqual(room.plan.versions.last?.markdown, "Save and verify a backup.")
    }

    func testPlanRoutingUsesStoredSourceAndKeepsImplementationInChat() throws {
        let plan = CodingPlan(id: UUID(), goal: "Plan backups", source: "",
                              configuration: .init(planner: planner, reviewers: []))
        let source = ChatSession(id: plan.id.uuidString, projectId: project.id)
        let child = ChatSession(id: UUID().uuidString, projectId: project.id, parentThreadId: source.id,
                                threadLabel: ChatSession.implementationLabel)
        state.threadStore.upsert(source.summary)
        try state.threadStore.saveCodingPlan(plan, implementation: child.summary)
        state.allSessionSummaries = [source.summary, child.summary]
        window.isInitialized = true

        state.selectSession(id: source.id, in: window)

        XCTAssertEqual(window.currentSessionId, source.id)
        XCTAssertNil(window.conversationOpening)
        let room = try XCTUnwrap(state.codingPlanRooms[plan.id])
        guard case .workspace(let cached) = state.codingPlanSource(for: source.id, thread: nil, label: nil) else {
            return XCTFail("The open plan should survive a missing thread snapshot")
        }
        XCTAssertTrue(cached === room)
        XCTAssertNil(state.codingPlanSource(for: child.id, thread: state.threadStore.fetch(id: child.id), label: nil))
    }

    func testCodexMessageBoundariesKeepProgressOutOfTheFinalPlan() async throws {
        let writer = backend(.codex)
        await writer.enqueueScript([
            .init(delay: 0, event: .textDelta("Checking the files.")),
            .init(delay: 0, event: .unknown(#"{"method":"item/completed","params":{"item":{"type":"agentMessage","phase":"commentary","text":"Checking the files."}}}"#)),
            .init(delay: 0, event: .unknown(#"{"method":"item/started","params":{"item":{"type":"agentMessage","phase":"final_answer"}}}"#)),
            .init(delay: 0, event: .textDelta("# Plan")),
            .init(delay: 0, event: .unknown(##"{"method":"item/completed","params":{"item":{"type":"agentMessage","phase":"final_answer","text":"# Plan"}}}"##)),
            .result(sessionId: "draft")
        ], forCwd: repo.path)
        let markdown = try await state.planningText(model: planner, prompt: "Draft a plan", cwd: repo.path)
        XCTAssertEqual(markdown, "# Plan")
    }

    func testStoppingALiveDraftResumesFromTheLastCompletedTurn() async throws {
        let writer = backend(.codex), critic = backend(.acp)
        await writer.enqueueScript([
            .init(delay: 0, event: .textDelta("Partial draft")),
            .assistantText("Abandoned draft", delay: 0.5), .result(sessionId: "stopped")
        ], forCwd: repo.path)
        let config = CodingPlan.Configuration(planner: planner, reviewers: [.init(model: reviewer, prompt: "Check tests")])
        try await state.startCodingPlan(goal: "Add a test", source: "", configuration: config,
                                        project: project, worktreePath: nil, worktreeBranch: nil, in: window)
        let id = try XCTUnwrap(window.currentSessionId)
        let room = try XCTUnwrap(state.codingPlanRoom(for: id))
        try await waitForText("Partial draft", in: room)
        XCTAssertTrue(room.plan.versions.isEmpty)
        let stopped = room.task
        room.stop()
        XCTAssertEqual(room.liveText, "")
        XCTAssertEqual(state.threadStore.codingPlan(for: id)?.nextStep, .draft)

        await answer("Replacement draft", using: writer)
        await answer("Review the test", using: writer)
        await answer("Reviewed", using: critic)
        await answer("Approved test plan", using: writer)
        state.resumeCodingPlan(room, cwd: repo.path)
        await room.task?.value
        await stopped?.value
        XCTAssertNil(room.plan.lastError)
        XCTAssertNil(room.plan.nextStep)
        XCTAssertEqual(state.threadStore.codingPlan(for: id)?.versions.map(\.markdown), ["Replacement draft", "Approved test plan"])
    }

    func testGlobalHistoryConversionUsesSelectedAgentAndRealDestinationProject() async throws {
        let chat = state.globalChatProject
        let session = ChatSession(id: UUID().uuidString, projectId: chat.id, title: "Cache request",
                                  messages: [ChatMessage(role: .user, content: "Save the cache atomically.")],
                                  agentProvider: .acp, model: reviewer.id, origin: .legacyRxCode)
        state.allSessionSummaries = [session.summary]
        await persistence.stubFullSession(session)
        let source = try await state.chatCreationSource(.init(.task, sessionID: session.id), in: window)
        XCTAssertEqual(source.model.id, reviewer.id)
        XCTAssertEqual(source.project.id, Project.globalChatID)
        XCTAssertTrue(source.transcript.contains("Save the cache atomically."))
        let chosen = backend(.codex)
        await answer("Task title\n\nTask details", using: chosen)
        await answer("Story title\n\nStory scope", using: chosen)
        let task = try await state.boardDraftFromChat(source, isStory: false, project: project, model: planner)
        let story = try await state.boardDraftFromChat(source, isStory: true, project: project, model: planner)
        guard case .task(let t, .form) = task, case .story(let s, .form) = story else { return XCTFail("Expected editable drafts") }
        XCTAssertEqual(t.sourceSessionKey, session.id)
        XCTAssertEqual(t.projectId, project.id)
        XCTAssertEqual(t.title, "Task title")
        XCTAssertEqual(t.details, "Task details")
        XCTAssertEqual(s.details, "Story scope")
        let requests = await chosen.receivedRequests
        XCTAssertTrue(requests.allSatisfy { $0.model == planner.id && $0.prompt.contains(source.transcript) })
        XCTAssertNil(state.task(id: t.id))
        XCTAssertFalse(state.stories().contains { $0.id == s.id })
    }
}
