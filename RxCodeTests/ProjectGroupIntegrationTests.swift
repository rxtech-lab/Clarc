import XCTest
import SwiftUI
import RxCodeChatKit
import RxCodeSync
import RxCodeCore
@testable import RxCode

extension CodingPlanTests {
    private func approvalView() throws -> ProjectGroupView {
        var create = GroupCommand(.create, groupID: UUID(), text: "Dashboard review", recipientID: "alex")
        create.projectID = UUID()
        create.members = [.init(id: "alex", name: "Alex", cloud: false), .init(id: "bea", name: "Bea", cloud: false)]
        var group = try ProjectGroup(create)
        try group.apply(.init(.note, groupID: group.id, text: "**Decision** · Keep the yellow Dashboard tab."))
        try group.apply(.init(.send, groupID: group.id, text: "Review the dashboard layout and ask Bea to check mobile."))
        guard let task = group.grant() else { throw GroupFailure("Missing assignment") }
        group.record(.awaitingApproval, attempt: task.attemptID)
        let approval = #"{"id":"approval-1","handoff":{"callID":"tool-4","recipientID":"bea","text":"Check the Dashboard tab at phone widths and verify the agreed color."},"reply":"The desktop layout is ready."}"#
        group.assignments[0].approval = try JSONDecoder().decode(GroupApproval.self, from: Data(approval.utf8))
        create.cloud = true
        create.members = [.init(id: "alex", name: "Alex", cloud: true), .init(id: "bea", name: "Bea", cloud: false)]
        var cloud = try ProjectGroup(create)
        cloud.assignments = group.assignments
        cloud.notes = group.notes
        return ProjectGroupView(projectID: cloud.projectID, projects: [], members: cloud.members, groups: [cloud],
                                creating: false, opening: cloud.id) { _ in }
    }

    func testPendingGroupApprovalDisplay() throws {
        let content = NSHostingView(rootView: try approvalView().background(Color(nsColor: .windowBackgroundColor)))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 580, height: 550), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.contentView = content
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        content.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
        content.cacheDisplay(in: content.bounds, to: bitmap)
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        XCTAssertFalse(data.isEmpty)
        if let path = ProcessInfo.processInfo.environment["RXCODE_GROUP_SCREEN"] {
            try data.write(to: URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent("approval.png"))
        }
    }

    func testGroupLedgerReopensAndDeduplicates() async throws {
        let a = GroupMember(id: UUID().uuidString, name: "Alex", cloud: false)
        let b = GroupMember(id: UUID().uuidString, name: "Bea", cloud: false)
        var create = GroupCommand(.create, groupID: UUID(), text: "Review", recipientID: a.id)
        create.projectID = project.id
        create.members = [a, b]
        let ids: Set<String> = [a.id, b.id]
        let ledger = GroupLedger(root: repo)
        _ = try await ledger.update(create, localIDs: ids)
        let message = GroupCommand(.send, groupID: create.groupID, text: "Review the design")
        let saved = try await ledger.update(message, localIDs: ids)
        let attempt = try XCTUnwrap(saved.first?.assignments.first?.attemptID)
        let reopened = GroupLedger(root: repo)
        let pending = try await reopened.update(localIDs: ids, outcomes: [attempt: .init(phase: .awaitingApproval)])
        XCTAssertEqual(pending.first?.assignments.first?.phase, .awaitingApproval)
        let handoff = GroupHandoff(callID: "call-91", recipientID: b.id, text: "Check mobile")
        let finished = try await reopened.update(message, localIDs: ids, outcomes: [
            attempt: .init(phase: .complete, text: "Reviewed.", handoff: handoff)
        ])
        XCTAssertEqual(finished.first?.assignments.last?.callID, "call-91")
        XCTAssertEqual(finished.first?.assignments.map(\.phase), [.complete, .running])
        XCTAssertEqual(finished.first?.assignments.first?.reply, "Reviewed.")
        XCTAssertEqual(finished.first?.assignments.last?.sender, a.name)
        let replay = try await reopened.update(message, localIDs: ids)
        XCTAssertEqual(finished, replay)
    }

    func testRemovalDuringApprovalAndPrunedReceipt() async throws {
        var create = GroupCommand(.create, groupID: UUID(), text: "Review", recipientID: "a")
        create.members = [.init(id: "a", name: "Alex", cloud: false), .init(id: "b", name: "Bea", cloud: false)]
        create.projectID = project.id
        let ids: Set<String> = ["a", "b"]
        let ledger = GroupLedger(root: repo)
        _ = try await ledger.update(create, localIDs: ids)
        let request = GroupCommand(.send, groupID: create.groupID, text: "Review")
        let saved = try await ledger.update(request, localIDs: ids)
        let run = try XCTUnwrap(saved.first?.assignments.first)
        let ticket = try await ledger.prepare(groupID: create.groupID, task: run)
        let restarted = GroupLedger(root: repo)
        let duplicate = try await restarted.prepare(groupID: create.groupID, task: run)
        XCTAssertEqual(duplicate, ticket)
        _ = try await ledger.markDispatched(groupID: create.groupID, attempt: run.attemptID)
        let started = try await ledger.updateReceipt(groupID: create.groupID, attempt: run.attemptID, start: true)
        XCTAssertTrue(started)
        let next = GroupCommand(.send, groupID: create.groupID, text: "Next", recipientID: "b")
        _ = try await ledger.update(next, localIDs: ids)
        let waiting = try await ledger.update(.init(.remove, groupID: create.groupID, recipientID: "a"),
                                              localIDs: ids, outcomes: [run.attemptID: .init(phase: .awaitingApproval)])
        XCTAssertEqual(waiting.first?.assignments.map(\.phase), [.awaitingApproval, .queued])
        let recovered = try await restarted.update(request, localIDs: ids, reconcile: true)
        XCTAssertEqual(recovered.first?.assignments.map(\.phase), [.unconfirmedStart, .queued])
        let again = try await restarted.updateReceipt(groupID: create.groupID, attempt: run.attemptID, start: true)
        XCTAssertFalse(again)
        try await restarted.updateReceipt(groupID: create.groupID, attempt: run.attemptID, session: "provider-9",
                                          result: .init(phase: .complete, text: "Private after removal"))
        let pruned = GroupLedger(root: repo)
        let done = try await pruned.update(request, localIDs: ids, reconcile: true)
        XCTAssertEqual(done.first?.assignments.map(\.phase), [.reassignmentRequired, .running])
        XCTAssertNil(done.first?.assignments.first?.reply)
        let receipt = try await pruned.prepare(groupID: create.groupID, task: run)
        XCTAssertEqual(receipt.jobID, ticket.jobID)
        XCTAssertEqual(receipt.session, "provider-9")
        XCTAssertEqual(receipt.result?.phase, .complete)
    }

    func testGroupStartSurvivesMissingAgentHistory() async throws {
        var create = GroupCommand(.create, groupID: UUID(), text: "Review", recipientID: "a")
        create.members = [.init(id: "a", name: "Alex", cloud: false)]
        create.projectID = project.id
        let ids: Set<String> = ["a"]
        let ledger = GroupLedger(root: repo)
        _ = try await ledger.update(create, localIDs: ids)
        let request = GroupCommand(.send, groupID: create.groupID, text: "Review")
        let saved = try await ledger.update(request, localIDs: ids)
        let original = try XCTUnwrap(saved.first?.assignments.first)
        let granted = try await ledger.markDispatched(groupID: create.groupID, attempt: original.attemptID)
        XCTAssertTrue(granted)
        let reopened = GroupLedger(root: repo)
        let recovered = try await reopened.update(request, localIDs: ids, reconcile: true)
        XCTAssertEqual(recovered.first?.assignments.map(\.phase), [.unconfirmedStart])
        let replay = try await reopened.markDispatched(groupID: create.groupID, attempt: original.attemptID)
        XCTAssertFalse(replay)
        var retry = GroupCommand(.retry, groupID: create.groupID)
        retry.attemptID = original.attemptID
        let retried = try await reopened.update(retry, localIDs: ids)
        let attempt = try XCTUnwrap(retried.first?.assignments.first)
        XCTAssertEqual(attempt.id, original.id)
        XCTAssertNotEqual(attempt.attemptID, original.attemptID)
        let done = try await reopened.update(localIDs: ids, outcomes: [attempt.attemptID: .init(phase: .complete, text: "Done")])
        let pruned = try await GroupLedger(root: repo).update(request, localIDs: ids, reconcile: true)
        XCTAssertEqual(pruned, done)
        XCTAssertEqual(pruned.first?.assignments.map(\.phase), [.complete])
    }
}

extension AgentHookTests {
    func testGroupToolBindsToActiveRunAndRequiresSuccessfulResult() async throws {
        let alex = try addAgent("Alex")
        let bea = try addAgent("Bea")
        var create = GroupCommand(.create, groupID: UUID(), text: "Layout", recipientID: alex.id.uuidString)
        create.projectID = project.id
        create.members = state.localGroupMembers
        var group = try ProjectGroup(create)
        try group.apply(.init(.send, groupID: group.id, text: "Review"))
        let task = try XCTUnwrap(group.grant())
        var job = AgentJob(id: task.attemptID, agentId: alex.id, kind: .subagent,
                           title: "Layout", prompt: "Review", status: .running)
        job.projectGroupID = group.id
        state.localGroups = [group]
        state.agentJobs.append(job)
        let tools = GroupTurnTools(state: state, attempt: task.attemptID).inProcess
        XCTAssertEqual(tools.tools.map(\.name), [GroupTurnTools.name])
        let input: [String: JSONValue] = ["recipientID": .string(bea.id.uuidString), "text": .string("Check the tab")]
        let result = try await tools.call(GroupTurnTools.name, .object(input))
        var call = ToolCall(id: "call-17", name: GroupTurnTools.name, input: input)
        XCTAssertNil(GroupTurnTools.completed(call))
        call.result = result.prettyJSONString
        XCTAssertEqual(GroupTurnTools.completed(call)?.callID, "call-17")
        call.isError = true
        XCTAssertNil(GroupTurnTools.completed(call))
        state.localGroups[0].remove(bea.id.uuidString)
        do {
            _ = try await tools.call(GroupTurnTools.name, .object(input))
            XCTFail("A removed member cannot receive a handoff.")
        } catch is IDEToolError {}
    }

    func testGroupMobileReplayAndCrossProviderHandoff() async throws {
        let alex = try addAgent("Alex")
        let bea = AgentProfile(name: "Bea", agent: TaskAgentConfig(provider: .codex, model: "gpt-5"))
        state.agentProfiles.append(bea)
        state.agentMemoryNotes = [.init(agentId: bea.id, content: "Personal secret")]
        let codex = MockAgentBackend(provider: .codex)
        state.agentBackendOverrides[.codex] = codex
        let first = UUID().uuidString
        let second = UUID().uuidString
        let call = ContentBlock.toolUse(id: "handoff-92", name: "mcp__rxcode-ide__ide__group_handoff",
                                        input: ["recipientID": .string(bea.id.uuidString), "text": .string("Test mobile")])
        await backend.enqueueScript([.systemInit(sessionId: first), .init(delay: 0.02, event: .assistant(.init(role: "assistant", content: [call]))),
                                     .init(delay: 0.02, event: .user(.init(toolUseId: "handoff-92", content: "Handoff accepted", isError: false))),
                                     .assistantText("Keep the yellow tab."), .result(sessionId: first)], forCwd: project.path)
        await codex.enqueueScript([.systemInit(sessionId: second), .assistantText("Confirmed."),
                                   .result(sessionId: second)], forCwd: project.path)
        var create = GroupCommand(.create, groupID: UUID(), text: "Dashboard", recipientID: alex.id.uuidString)
        create.projectID = project.id
        create.members = state.localGroupMembers
        try await state.performGroupCommand(create)
        try await state.performGroupCommand(.init(.note, groupID: create.groupID, text: "Use the sidebar."))
        var request = AgentRequestPayload(operation: .projectGroup)
        request.groupCommand = .init(.send, groupID: create.groupID, text: "Review")
        _ = try await state.performPhoneAgentRequest(request)
        _ = try await state.performPhoneAgentRequest(request)
        state.startGroupMonitor()
        defer { state.groupMonitor?.cancel() }
        for _ in 0..<150 {
            if state.localGroups.first?.assignments.last?.reply == "Confirmed." { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        let tasks = try XCTUnwrap(state.localGroups.first).assignments
        XCTAssertEqual(tasks.map(\.phase), [.complete, .complete])
        XCTAssertEqual(tasks.map(\.recipient), ["Alex", "Bea"])
        XCTAssertEqual(tasks.last?.sender, "Alex")
        XCTAssertEqual(tasks.last?.callID, "handoff-92")
        // Pruning Agent Hub history must leave both receipts and the visible replies intact.
        state.agentJobs.removeAll { $0.projectGroupID == create.groupID }
        _ = try await state.performPhoneAgentRequest(request)
        let replayed = try XCTUnwrap(state.localGroups.first).assignments
        XCTAssertEqual(replayed, tasks)
        XCTAssertEqual(Set(replayed.compactMap(\.replyID)).count, 2)
        XCTAssertFalse(state.agentJobs.contains { $0.projectGroupID == create.groupID })
        let firstRequests = await backend.receivedRequests
        let secondRequests = await codex.receivedRequests
        XCTAssertEqual(firstRequests.count, 1)
        XCTAssertEqual(secondRequests.count, 1)
        let prompt = try XCTUnwrap(secondRequests.first?.prompt)
        XCTAssertTrue(prompt.contains("Keep the yellow tab."))
        XCTAssertTrue(prompt.contains("Use the sidebar."))
        XCTAssertFalse(prompt.contains("Personal secret"))
        XCTAssertTrue(queued(alex.session).isEmpty)
    }
}
