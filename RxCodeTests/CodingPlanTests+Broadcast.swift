import XCTest
import RxCodeCore
@testable import RxCode

extension CodingPlanTests {
    func testBroadcastAndHostReasonsSurviveReloadOutsideThePlan() throws {
        var plan = CodingPlan(id: UUID(), goal: "Edit", source: "", configuration: .init(planner: planner, reviewers: []))
        plan.finish(.draft, text: "On air: Starting with two stages.\nBuild once.\n\nShip immediately.")
        plan.finish(.revise("Make delivery safer."), text: """
            On air: The host added checks before delivery.
            Edit reason: Rebuilding catches stale assets.
            Build twice.

            Edit reason: Verification protects the release.
            Ship after verification.
            """)
        let saved = try JSONDecoder().decode(CodingPlan.self, from: JSONEncoder().encode(plan))
        let version = try XCTUnwrap(saved.versions.last)
        XCTAssertEqual(version.markdown, "Build twice.\n\nShip after verification.")
        XCTAssertEqual(version.edits.compactMap(\.comment), ["Rebuilding catches stale assets.", "Verification protects the release."])
        XCTAssertEqual(version.edits.first?.userComments, ["Make delivery safer."])
        XCTAssertEqual(saved.contributions.last?.briefing, "The host added checks before delivery.")
    }

    func testRadioPublishesBriefingBeforeDraftFinishes() async throws {
        let writer = backend(.codex)
        await writer.enqueueScript([.init(delay: 0, event: .textDelta("On air: Start with recovery.\n# Draft")),
                                    .result(sessionId: "draft", delay: 0.6)], forCwd: repo.path)
        await answer("On air: The recovery check is ready.\n# Final", using: writer)
        try await state.startCodingPlan(goal: "Review recovery", source: "", configuration: .init(planner: planner, reviewers: []),
                                        project: project, worktreePath: nil, worktreeBranch: nil, in: window)
        let id = try XCTUnwrap(window.currentSessionId)
        let room = try XCTUnwrap(state.codingPlanRoom(for: id))
        try await waitForText("# Draft", in: room)
        XCTAssertEqual(room.dispatch?.text, "Planner. Start with recovery.")
        XCTAssertTrue(room.plan.versions.isEmpty)
        await room.task?.value
        XCTAssertEqual(room.dispatch?.text, "Host. The recovery check is ready.")
        XCTAssertEqual(state.threadStore.codingPlan(for: id)?.versions.last?.markdown, "# Final")
    }

    func testLiveRadioWaitsForCompleteDispatchAndPreservesCode() {
        let partial = CodingPlanBroadcast("On air: We need", hostRevision: false, streaming: true)
        XCTAssertNil(partial.briefing)
        XCTAssertTrue(partial.body.isEmpty)
        let code = "```text\nEdit reason: example\n```\n"
        let complete = CodingPlanBroadcast("On air: Explain the syntax.\n" + code, hostRevision: true)
        XCTAssertEqual(complete.briefing, "Explain the syntax.")
        XCTAssertEqual(complete.body, code)
        XCTAssertEqual(CodingPlanBroadcast(code, hostRevision: false).body, code)
    }
}
