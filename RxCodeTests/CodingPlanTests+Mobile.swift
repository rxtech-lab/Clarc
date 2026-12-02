import XCTest
import RxCodeCore
import RxCodeSync
@testable import RxCode

extension CodingPlanTests {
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
