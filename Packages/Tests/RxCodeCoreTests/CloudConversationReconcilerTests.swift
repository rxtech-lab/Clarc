import Foundation
import Testing
@testable import RxCodeCore

@Suite("Cloud Agent stream reconciliation")
struct CloudConversationReconcilerTests {
    @Test func leavesTheCursorAtTheFirstGapUntilHistoryFillsIt() {
        var stream = CloudConversationReconciler(lastReceivedSeq: 1)
        #expect(stream.receive(message(3)).isEmpty)
        #expect(stream.hasGap)
        #expect(stream.lastReceivedSeq == 1)

        stream.beginHistory()
        let result = stream.finishHistory([message(2)])
        #expect(result.map(\.seq) == [2, 3])
        #expect(stream.lastReceivedSeq == 3)
        #expect(!stream.hasGap)
    }

    @Test func buffersAndDeduplicatesLiveEventsDuringHistoryLoad() {
        var stream = CloudConversationReconciler(lastReceivedSeq: 4)
        stream.beginHistory()
        #expect(stream.receive(message(6)).isEmpty)
        #expect(stream.receive(message(7)).isEmpty)
        #expect(stream.receive(message(6)).isEmpty)
        #expect(stream.lastReceivedSeq == 4)

        let result = stream.finishHistory([message(5), message(6), message(6)])
        #expect(result.map(\.seq) == [5, 6, 7])
        #expect(stream.lastReceivedSeq == 7)
        #expect(stream.receive(message(6)).isEmpty)
        #expect(stream.receive(message(8)).map(\.seq) == [8])
    }

    @Test func aSecondReconnectRetainsMessagesBeyondAnUnresolvedGap() {
        var stream = CloudConversationReconciler(lastReceivedSeq: 1)
        stream.beginHistory()
        #expect(stream.receive(message(5)).isEmpty)
        #expect(stream.finishHistory([message(2), message(4)]).map(\.seq) == [2])
        #expect(stream.lastReceivedSeq == 2)

        stream.beginHistory()
        #expect(stream.finishHistory([message(3), message(5)]).map(\.seq) == [3, 4, 5])
        #expect(stream.lastReceivedSeq == 5)
    }

    @Test func readsBeforeDeliveryWaitForTheMatchingMessageAndSurviveEchoes() throws {
        let turn = try JSONDecoder().decode(CloudTurnActivity.self, from: Data("""
            {"kind":"agent_turn","status":"pending","createdAt":"2026-12-11T00:00:02.123Z",
             "detail":{"triggerKind":"message","triggerId":"sent","triggerSeq":2}}
            """.utf8))
        let read = try #require(turn.readReceipt)
        var stream = CloudConversationReconciler(lastReceivedSeq: 0)
        let sent = CloudMessage(id: "sent", conversationId: "conversation", seq: 2, senderType: "user",
                                senderId: "me", senderName: "You", text: "Hello", createdAt: "2026-12-11T00:00:00Z")
        #expect(stream.receiveRead(read) == nil)
        #expect(stream.receive(sent).isEmpty)
        #expect(stream.lastReceivedSeq == 0)
        let delivered = try #require(stream.finishHistory([message(1)]).last)
        #expect(delivered.agentReadAt != nil)
        #expect(delivered.agentReadAt == read.date)
        #expect(sent.preservingRead(from: delivered) == delivered)
        #expect(delivered.applying(read) == nil)
        let later = CloudAgentReadReceipt(messageId: "sent", seq: 2, readAt: "2026-12-11T00:00:04Z")
        #expect(delivered.applying(later) == nil)
        #expect(stream.receiveRead(later) == .agentRead(later))
        #expect(sent.applying(.init(messageId: "other", seq: 2, readAt: read.readAt)) == nil)
        #expect(sent.applying(.init(messageId: "sent", seq: 3, readAt: read.readAt)) == nil)
        #expect(stream.receiveRead(.init(messageId: "sent", seq: 2, readAt: "invalid")) == nil)
        #expect(message(1).applying(.init(messageId: "message-1", seq: 1, readAt: read.readAt)) == nil)
        let cached = try JSONDecoder().decode(CloudMessage.self, from: JSONEncoder().encode(delivered))
        #expect(cached == delivered)
    }

    @Test func scheduledTurnsAndJobStatusAloneDoNotImplyReads() throws {
        let activity = try JSONDecoder().decode(CloudTurnActivity.self, from: Data("""
            {"kind":"agent_turn","status":"pending","createdAt":"2026-12-11T00:00:02Z",
             "detail":{"triggerKind":"schedule","triggerId":"sent"}}
            """.utf8))
        #expect(activity.readReceipt == nil)
        let old = try JSONDecoder().decode(CloudAgentReplyState.self, from: Data("""
            {"messageId":"sent","turns":[{"agentId":"a","status":"running"}]}
            """.utf8))
        #expect(old.latestRead == nil)
        #expect(old.isActive)
    }

    private func message(_ seq: Int) -> CloudMessage {
        CloudMessage(
            id: "message-\(seq)",
            conversationId: "conversation",
            seq: seq,
            senderType: "agent",
            senderId: "agent",
            senderName: "Agent",
            text: "Reply \(seq)",
            createdAt: "2026-12-11T00:00:00Z"
        )
    }
}
