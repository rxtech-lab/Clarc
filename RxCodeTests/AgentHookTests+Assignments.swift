import RxCodeCore
import RxCodeSync
import XCTest
@testable import RxCode

extension AgentHookTests {
    func testNewHelperUsesWorkerToolsAndReportsToTheOriginatingConversation() async throws {
        let owner = try addAgent("Nova")
        let worker = UUID().uuidString
        await backend.enqueueScript([.systemInit(sessionId: worker), .assistantText("Sidebar fixed."), .result(sessionId: worker)], forCwd: project.path)
        let job = try state.assignWork(agentId: owner.id, request: .init(title: "Fix sidebar", prompt: "Fix width", projectID: project.id),
                                       parentSessionId: owner.session)
        try await waitUntil("one final report") { self.queued(owner.session).count == 1 }
        let finished = try XCTUnwrap(state.agentJob(id: job.id))
        XCTAssertEqual(finished.status, .succeeded)
        XCTAssertEqual(finished.sessionKey, worker)
        XCTAssertEqual(finished.resultSummary, "Sidebar fixed.")
        XCTAssertEqual(finished.reports.count, 1)
        XCTAssertTrue(queued(owner.session)[0].contains("Sidebar fixed."))
        let requests = await backend.receivedRequests
        XCTAssertEqual(requests.map(\.toolPolicy.role), [.helper])
        XCTAssertEqual(state.agentToolRole(forSession: owner.session), .mainAgent)
        XCTAssertThrowsError(try state.checkToolRole(IDEToolRegistry.agentRunBackgroundTaskTool.name, sessionKey: owner.session))
        XCTAssertEqual(state.agentToolRole(forSession: worker), .direct)
    }

    func testWaitingAssignmentAndOverdueChecksStayWithTheirWorker() async throws {
        let owner = try addAgent("Nova")
        let worker = addConversation(to: project.id)
        let originalTurn = state.stateForSession(worker).activeStreamId
        let job = try state.assignWork(agentId: owner.id, request: .init(title: "Fix sidebar", prompt: "Fix width", threadID: worker),
                                       parentSessionId: owner.session)
        try await waitUntil("assignment queued in busy thread") { self.queued(worker) == ["Fix width"] }
        let time = Date.now.addingTimeInterval(-60)
        let first = try state.scheduleCheck(jobID: job.id, at: time, reason: "Build", prompt: "Check result")
        let second = try state.scheduleCheck(jobID: job.id, at: time.addingTimeInterval(1), reason: "Tests", prompt: "Check result")
        for _ in 0..<2 { state.deliverDueChecks([second, first], jobID: job.id) }
        try await waitUntil("coalesced check") { self.queued(worker).count == 2 }
        XCTAssertEqual(state.agentJob(id: job.id)?.deliveries.filter { $0.kind == .check }.map(\.id), [first.id])
        XCTAssertTrue(queued(worker)[1].contains("Tests"))
        XCTAssertEqual(state.assignmentPresentation(try XCTUnwrap(state.agentJob(id: job.id))).phase, .waiting)
        await state.cancelAgentJob(job.id)
        XCTAssertTrue(queued(worker).isEmpty)
        XCTAssertNil(state.nextCheck(forAssignment: job.id))
        XCTAssertEqual(state.stateForSession(worker).activeStreamId, originalTurn)
    }

    func testRestartLeavesUnconfirmedCheckForUserDecision() async throws {
        let owner = try addAgent("Nova")
        let worker = addConversation(to: project.id, busy: false)
        var job = AgentJob(agentId: owner.id, kind: .subagent, title: "Check build", prompt: "Check build",
                           status: .running, sessionKey: worker, parentSessionId: owner.session)
        var check = AgentJob.Delivery(kind: .check, text: "Check result")
        check.state = .sending
        job.record(check)
        state.recordAgentJob(job)
        await state.flushAgentHub()
        let saved = await state.agentHubStore.load()
        state.agentJobs = saved.jobs
        await state.recoverAssignments()
        await state.recoverAssignments()
        XCTAssertEqual(state.agentJob(id: job.id)?.unconfirmedDelivery?.id, check.id)
        let requests = await backend.receivedRequests
        XCTAssertTrue(requests.isEmpty)
        XCTAssertTrue(queued(worker).isEmpty)
    }

    func testApprovalFallbackAndLateContactProduceOneMessage() async throws {
        let owner = try addAgent("Nova")
        let worker = addConversation(to: project.id)
        let turn = try XCTUnwrap(state.stateForSession(worker).activeStreamId)
        var job = AgentJob(agentId: owner.id, kind: .subagent, title: "Fix sidebar", prompt: "Fix width",
                           status: .running, sessionKey: worker, parentSessionId: owner.session)
        job.record(.init(id: turn, kind: .assignment, text: job.prompt))
        state.recordAgentJob(job)
        state.agentIntakeClock = clock
        XCTAssertTrue(state.assignmentNeedsUser(promptID: "permission", sessionKey: worker, title: "Edit", isQuestion: false))
        XCTAssertEqual(state.assignmentPresentation(try XCTUnwrap(state.agentJob(id: job.id))).phase, .needsApproval)
        clock.advance(by: .seconds(59))
        XCTAssertTrue(state.agentProfile(id: owner.id)!.phoneMessages.isEmpty)
        clock.advance(by: .seconds(1))
        XCTAssertEqual(state.agentProfile(id: owner.id)?.phoneMessages.count, 1)
        XCTAssertNotNil(state.claimAgentContact(sessionKey: owner.session, approvalID: "permission"))
        XCTAssertNotNil(state.agentJob(id: job.id)?.pendingApproval)
        try await waitUntil("approval routed to owner") { !self.queued(owner.session).isEmpty }
    }

    func testSubagentPromptShowsInMainConversationAndReachesMainAgent() async throws {
        let owner = try addAgent("Nova")
        let subagents = try XCTUnwrap(state.agentProfile(id: owner.id)).subagentProjectId
        let helper = addConversation(to: subagents)
        state.queuePermissionRequest(PermissionRequest(
            id: "helper-edit", toolName: "Edit", toolInput: [:], runToken: "token", sessionId: helper
        ))
        let request = try XCTUnwrap(state.mobilePendingRequests["helper-edit"])
        XCTAssertEqual(request.relaySessionId, owner.session)
        XCTAssertTrue(request.isShown(inSession: owner.session))
        XCTAssertTrue(request.isShown(inSession: helper))
        XCTAssertTrue(request.isRelayed(toSession: owner.session))
        XCTAssertEqual(state.helperPromptSourceTitle(forSession: helper), "Chat")
        try await waitUntil("prompt relayed to owner") { !self.queued(owner.session).isEmpty }
        XCTAssertTrue(queued(owner.session)[0].contains("approval_id: helper-edit"))
        XCTAssertTrue(queued(owner.session)[0].contains("thread_id: \(helper)"))

        // Repeats of the same prompt are told once.
        state.queuePermissionRequest(request)
        try await settle()
        XCTAssertEqual(queued(owner.session).count, 1)

        // The main agent's own prompts already show in its conversation.
        state.queuePermissionRequest(PermissionRequest(
            id: "own-edit", toolName: "Edit", toolInput: [:], runToken: "token", sessionId: owner.session
        ))
        XCTAssertNil(state.mobilePendingRequests["own-edit"]?.relaySessionId)
    }

    func testCalendarOnlyCountsCurrentTimedEvents() {
        let now = Date.now
        let event = CalendarBusyEntry(start: now.addingTimeInterval(-60), end: now.addingTimeInterval(60))
        var ignored: [CalendarBusyEntry] = []
        for flag in [\CalendarBusyEntry.isAllDay, \.isMarkedFree, \.isCanceled, \.isDeclined] {
            var entry = event
            entry[keyPath: flag] = true
            ignored.append(entry)
        }
        XCTAssertEqual(CalendarBusyEntry.availability(of: ignored, at: now), .free)
        let next = CalendarBusyEntry(start: event.end, end: event.end.addingTimeInterval(60))
        XCTAssertEqual(CalendarBusyEntry.availability(of: [next, event], at: now), .busy(until: next.end))
    }
}
