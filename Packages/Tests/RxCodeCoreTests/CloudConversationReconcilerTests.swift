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
