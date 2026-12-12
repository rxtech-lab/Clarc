import Foundation
import RxCodeCore
import XCTest
@testable import RxCode

extension AgentHookTests {
    func testChatDuringReportStartupRetriesWhenProviderAcceptsTurn() async throws {
        let agent = try addAgent("Coordinator")
        let turn = try XCTUnwrap(state.stateForSession(agent.session).activeStreamId)
        state.agentReportTurns.insert(turn)
        state.agentIntakeClock = clock
        _ = try await state.receiveAgentMessage(agent.id, text: "Any news?")
        clock.advance(by: .milliseconds(400))
        try await waitUntil("startup declined live input") { await self.backend.declinedSteerCount == 1 }
        try await waitUntil("chat waiting") { !self.state.agentBatchDeliveries.contains(agent.id) }
        await backend.setAcceptsSteering(true)
        state.agentTurnAccepted(turn)
        try await waitUntil("chat delivered before report finished") { await self.backend.steeredPrompts.count == 1 }
        try await waitUntil("batch cleared") { !self.state.hasPendingAgentChat(in: agent.session) }
        XCTAssertFalse(state.agentReportTurns.contains(turn))
        XCTAssertEqual(state.stateForSession(agent.session).activeStreamId, turn)
    }

    func testPendingChatWinsAfterDeclinedSteerThenReportsDrainInOrder() async throws {
        let agent = try addAgent("Priority")
        let active = try XCTUnwrap(state.stateForSession(agent.session).activeStreamId)
        state.agentIntakeClock = clock
        let messageID = UUID()
        _ = try await state.receiveAgentMessage(agent.id, text: "Who is this?", messageID: messageID)
        clock.advance(by: .seconds(3))
        try await waitUntil("steer declined") { await self.backend.declinedSteerCount == 1 }
        try await waitUntil("batch held") { !self.state.agentBatchDeliveries.contains(agent.id) }
        await state.deliverAgentNotice(to: agent.id, preferredSession: agent.session) { _ in
            AgentNotice(text: "First notice", displayText: "")
        }
        state.finalizeStreamSession(for: agent.session)
        // The normal flush races ahead of agentTurnEnded.
        await state.flushNextQueuedMessageIfNeeded(sessionID: agent.session)
        await state.deliverAgentNotice(to: agent.id, preferredSession: agent.session) { _ in
            AgentNotice(text: "Second notice", displayText: "")
        }
        XCTAssertEqual(queued(agent.session), ["First notice", "Second notice"])
        state.agentTurnEnded(active, sessionKey: agent.session)
        try await waitUntil("chat and both reports") { await self.backend.receivedRequests.count == 3 }
        try await settle()
        let prompts = await backend.receivedRequests.map(\.prompt)
        XCTAssertEqual(prompts.filter { $0.contains("Who is this?") }.count, 1)
        XCTAssertTrue(prompts.first?.contains("Who is this?") == true)
        XCTAssertTrue(prompts.dropFirst().first?.contains("First notice") == true)
        XCTAssertTrue(prompts.last?.contains("Second notice") == true)
        XCTAssertTrue(queued(agent.session).isEmpty)
        XCTAssertFalse(state.hasPendingAgentChat(in: agent.session))
        XCTAssertEqual(state.stateForSession(agent.session).messages.first { $0.id == messageID }?.agentHasRead, true)
    }

    func testNoticeWaitsDuringChatBatchingOnlyInThatConversation() async throws {
        let agent = try addAgent("Chat", busy: false)
        let other = try addAgent("Other", busy: false)
        state.agentIntakeClock = clock
        _ = try await state.receiveAgentMessage(agent.id, text: "Hello")
        for target in [agent, other] {
            await state.deliverAgentNotice(to: target.id, preferredSession: target.session) { _ in
                AgentNotice(text: "Notice for \(target.session)", displayText: "")
            }
        }
        try await waitUntil("other conversation started") { await self.backend.receivedRequests.count == 1 }
        XCTAssertEqual(queued(agent.session), ["Notice for \(agent.session)"])
        let request = await backend.receivedRequests.first
        XCTAssertTrue(request?.prompt.contains(other.session) == true)
        clock.advance(by: .seconds(3))
        try await waitUntil("chat followed by notice") { await self.backend.receivedRequests.count == 3 }
        try await settle()
        XCTAssertTrue(queued(agent.session).isEmpty)
    }
}
