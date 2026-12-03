import XCTest
import RxCodeCore
import RxCodeSync
@testable import RxCode

extension CodingPlanTests {
    func testDesignOnlyChangesKeepMobileRevisionAndDebatePrivate() async throws {
        let room = try savedDesignRoom(), mock = try designFixture()
        let initial = room.revision
        var notifications = 0
        state.threadStore.onCodingPlansChanged = { notifications += 1 }
        let speaker = backend(.codex)
        await answer(fenced(DesignOutline(mock).json), using: speaker)
        for screen in mock.screens { await answer(fenced(DesignReply.json(screen)), using: speaker) }
        state.generateDesign(room: room, cwd: repo.path)
        await room.designTask?.value
        let version = try XCTUnwrap(room.designVersions.first)
        try state.addDesignComment(.init(planID: room.plan.id, versionID: version.id, screenID: "home", nodeID: "favorites",
                                         nodeLabel: "", text: "Private design feedback"), room: room)
        XCTAssertEqual(room.revision, initial)
        XCTAssertEqual(notifications, 0)
        let data = try await state.performMobileDebate(.read(sessionID: room.plan.id.uuidString, knownRevision: nil))
        let snapshot = String(decoding: data, as: UTF8.self)
        for text in ["rxdesign", "Private design feedback", "Favorites only", "Drawing screen"] { XCTAssertFalse(snapshot.contains(text)) }
        try state.approveDesign(version.id, room: room)
        try state.approveDesign(version.id, room: room)
        XCTAssertNotEqual(room.revision, initial)
        XCTAssertEqual(notifications, 1)
    }

    func testPairedDebateCreationHistoryAndMessageRetry() async throws {
        let model = try XCTUnwrap(state.codingModelSections.flatMap(\.models).first { $0.provider == .acp })
        let speaker = backend(.acp)
        await answer("First draft", using: speaker)
        await answer("Finished plan", using: speaker)
        let create = DebateRequest.create(id: UUID(), projectID: project.id, goal: "Plan backups", planner: model,
                                          host: nil, reviewers: [])
        let decoder = JSONDecoder()
        let data = try await state.performMobileDebate(create)
        let summary = try decoder.decode(SessionSummary.self, from: data)
        XCTAssertEqual(summary.threadLabel, ChatSession.codingPlanLabel)
        let retry = try await state.performMobileDebate(create)
        XCTAssertEqual(try decoder.decode(SessionSummary.self, from: retry).id, summary.id)
        let room = try XCTUnwrap(state.codingPlanRoom(for: summary.id))
        await room.task?.value
        let read = try await state.performMobileDebate(.read(sessionID: summary.id, knownRevision: nil))
        let before = try decoder.decode(DebateSnapshot.self, from: read)
        XCTAssertEqual(before.messages?.map(\.text), ["First draft", "Finished plan"])
        XCTAssertEqual(before.versions?.map(\.markdown), ["First draft", "Finished plan"])
        XCTAssertEqual(before.messages?.map(\.versionID), before.versions?.map(\.id))
        XCTAssertEqual(before.canResume, false)
        do {
            _ = try await state.performMobileDebate(.resume(sessionID: summary.id))
            XCTFail("A finished debate has nothing to resume")
        } catch {}
        let unchanged = try await state.performMobileDebate(.read(sessionID: summary.id, knownRevision: before.revision))
        let unchangedSnapshot = try decoder.decode(DebateSnapshot.self, from: unchanged)
        XCTAssertNil(unchangedSnapshot.messages)
        XCTAssertNil(unchangedSnapshot.versions)
        await answer("Use local storage", using: speaker)
        let followUp = DebateRequest.message(sessionID: summary.id, id: UUID(), text: "Where?")
        _ = try await state.performMobileDebate(followUp)
        _ = try await state.performMobileDebate(followUp)
        await room.task?.value
        state.codingPlanRooms.removeAll()
        let reload = try await state.performMobileDebate(.read(sessionID: summary.id, knownRevision: before.revision))
        let after = try decoder.decode(DebateSnapshot.self, from: reload)
        XCTAssertEqual(after.messages?.map(\.text), ["First draft", "Finished plan", "Where?", "Use local storage"])
        XCTAssertEqual(state.allSessionSummaries.count, 1)
        XCTAssertNil(window.currentSessionId)
    }

    func testChangeSpeakingHostAndRestorePlannerFromMobile() async throws {
        let replacement = try XCTUnwrap(state.codingModelSections.flatMap(\.models).first { $0.provider == .acp })
        let writer = backend(.codex), original = backend(.claudeCode), substitute = backend(.acp)
        await answer("Draft", using: writer)
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        await original.enqueueScript([.init(delay: 0, event: .textDelta("Writing final plan")),
            .result(sessionId: "host", sideEffect: { for await _ in gate {} })], forCwd: repo.path)
        await answer("Updated final plan", using: substitute)
        let id = try await state.startCodingPlan(goal: "Plan backups", source: "",
            configuration: .init(planner: planner, hostOverride: host, reviewers: []),
            project: project, worktreePath: nil, worktreeBranch: nil, in: nil)
        let room = try XCTUnwrap(state.codingPlanRoom(for: id))
        try await waitForText("Writing final plan", in: room)
        _ = try await state.performMobileDebate(.updateHost(sessionID: id, host: replacement))
        release.finish()
        await room.task?.value
        XCTAssertEqual(room.plan.contributions.map(\.text), ["Draft", "Updated final plan"])
        XCTAssertEqual(room.plan.contributions.last?.model, replacement)
        state.codingPlanRooms.removeAll()
        let data = try await state.performMobileDebate(.read(sessionID: id, knownRevision: nil))
        let snapshot = try JSONDecoder().decode(DebateSnapshot.self, from: data)
        XCTAssertEqual(snapshot.hostOverride, replacement)
        XCTAssertEqual(snapshot.canEditHost, true)
        _ = try await state.performMobileDebate(.updateHost(sessionID: id, host: nil))
        let saved = try XCTUnwrap(state.threadStore.codingPlan(for: id))
        XCTAssertNil(saved.configuration.hostOverride)
        XCTAssertEqual(saved.configuration.host, planner)
        XCTAssertEqual(saved.contributions.last?.model, replacement)
    }

    func testPairedDebateEditsReadyReviewerAndRestoresSelection() async throws {
        let models = state.codingModelSections.flatMap(\.models)
        let original = try XCTUnwrap(models.first { $0.provider == .acp })
        let replacement = try XCTUnwrap(models.first { $0.provider != .acp })
        let speaker = backend(.acp)
        for response in ["Draft", "Agenda", "Review", "Final plan"] { await answer(response, using: speaker) }
        var reviewer = DebateReviewer(model: original, prompt: "Check backups")
        let id = UUID()
        _ = try await state.performMobileDebate(.create(id: id, projectID: project.id, goal: "Plan storage",
                                                        planner: original, host: nil, reviewers: [reviewer]))
        let room = try XCTUnwrap(state.codingPlanRoom(for: id.uuidString))
        await room.task?.value
        reviewer.model = replacement
        reviewer.prompt = "Check recovery"
        _ = try await state.performMobileDebate(.updateReviewer(sessionID: id.uuidString, reviewer: reviewer))
        state.codingPlanRooms.removeAll()
        let read = try await state.performMobileDebate(.read(sessionID: id.uuidString, knownRevision: nil))
        let snapshot = try JSONDecoder().decode(DebateSnapshot.self, from: read)
        XCTAssertEqual(snapshot.reviewers, [reviewer])
        XCTAssertEqual(snapshot.messages?.first { $0.speaker == "Reviewer 1" }?.model, original.displayName)
        XCTAssertEqual(snapshot.canImplement, true)
    }

    func testMobileReviewShowsUnappliedSuggestionsAsDiff() {
        let review = CodingPlanReview("Looks good.\n```suggestion\nold step\n---\nnew step\n```")
        XCTAssertEqual(AppState.mobileReviewMarkdown(review, applied: [], streaming: false),
                       "Looks good.\n\n**Suggested change**\n```diff\n- old step\n+ new step\n```")
        XCTAssertEqual(AppState.mobileReviewMarkdown(review, applied: review.edits, streaming: false), "Looks good.")
    }

    func testPairedDebateImplementsPlanWithoutChangingDesktopWindow() async throws {
        let model = try XCTUnwrap(state.codingModelSections.flatMap(\.models).first { $0.provider == .acp })
        let speaker = backend(.acp)
        await answer("First draft", using: speaker)
        await answer("Finished plan", using: speaker)
        let decoder = JSONDecoder()
        let created = try await state.performMobileDebate(.create(id: UUID(), projectID: project.id, goal: "Plan backups",
                                                                  planner: model, host: nil, reviewers: []))
        let sessionID = try decoder.decode(SessionSummary.self, from: created).id
        let room = try XCTUnwrap(state.codingPlanRoom(for: sessionID))
        await room.task?.value
        let read = try await state.performMobileDebate(.read(sessionID: sessionID, knownRevision: nil))
        let snapshot = try decoder.decode(DebateSnapshot.self, from: read)
        XCTAssertEqual(snapshot.canImplement, true)
        XCTAssertEqual(snapshot.planner?.key, model.key)
        XCTAssertEqual(snapshot.implementationThreadIDs, [])
        let version = try XCTUnwrap(snapshot.versions?.last)

        let resultID = UUID().uuidString
        await speaker.enqueueScript([.systemInit(sessionId: resultID), .assistantText("Implemented"), .result(sessionId: resultID)],
                                    forCwd: repo.path)
        let reply = try await state.performMobileDebate(.implement(sessionID: sessionID, versionID: version.id,
                                                                   model: model, effort: nil))
        let implementation = try decoder.decode(SessionSummary.self, from: reply)
        XCTAssertNotEqual(implementation.id, sessionID)
        XCTAssertEqual(implementation.projectId, project.id)
        XCTAssertNil(window.currentSessionId)
        XCTAssertEqual(state.threadStore.codingPlan(for: sessionID)?.approvedVersionID, version.id)
        let after = try await state.performMobileDebate(.read(sessionID: sessionID, knownRevision: nil))
        let approved = try decoder.decode(DebateSnapshot.self, from: after)
        XCTAssertTrue(approved.approved)
        XCTAssertEqual(approved.implementationThreadIDs?.count, 1)
    }
}
