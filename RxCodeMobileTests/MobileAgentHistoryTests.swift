import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import XCTest
@testable import RxCodeMobile

final class MobileAgentHistoryTests: XCTestCase {
    func testOlderSnapshotPreservesLiveReadReceipt() {
        var delivered = ChatMessage(role: .user, content: "Follow-up")
        delivered.agentHasRead = false
        var read = delivered
        read.markAgentRead()
        var history = MobileAgentHistory(messages: [read])
        history.apply([delivered], hasMore: false)
        XCTAssertEqual(history.messages, [read])
    }

    @MainActor
    func testProjectChatRestoresCompletedReplyFromDiskAndKeepsItOnRefresh() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let peer = "test-desktop"
        let session = "project-thread"
        let prompt = ChatMessage(role: .user, content: "How is it going?")
        let started = ChatMessage(role: .assistant, isStreaming: true)
        var reply = started
        reply.content = "Finished"
        reply.isStreaming = false
        reply.isResponseComplete = true

        let state = MobileAppState(agentHistoryCache: MobileAgentHistoryCache(root: root))
        state.isPaired = true
        state.pairedDesktopPubkey = peer
        // Subscribe through the normal project-chat entry point. The test
        // has no connected relay.
        await state.subscribe(to: session)
        state.applyThreadHistoryPage([prompt], hasMore: false, session: session)
        state.applySessionUpdate(.init(sessionID: session, kind: .messageAppended, message: started))
        state.applySessionUpdate(.init(sessionID: session, kind: .messageUpdated, message: reply))
        state.applyThreadHistoryPage([prompt], hasMore: false, session: session)
        XCTAssertEqual(state.messages(sessionID: session), [prompt, reply])

        // Wait for enqueued disk writes, then open through a fresh state and
        // cache instance to exercise restoration without a desktop snapshot.
        let saved = await state.agentHistoryCache.load(MobileAgentHistory.self, peer: peer, session: session)
        XCTAssertEqual(saved?.messages, [prompt, reply])
        let reopened = MobileAppState(agentHistoryCache: MobileAgentHistoryCache(root: root))
        reopened.isPaired = true
        reopened.pairedDesktopPubkey = peer
        await reopened.subscribe(to: session)
        XCTAssertEqual(reopened.messages(sessionID: session), [prompt, reply])
        var oldSnapshot = started
        oldSnapshot.isStreaming = false
        reopened.applyThreadHistoryPage([prompt, oldSnapshot], hasMore: false, session: session)
        XCTAssertEqual(reopened.messages(sessionID: session), [prompt, reply])
    }

    func testDisjointRefreshKeepsCachedHistoryAndFillsTheGapInOrder() {
        let messages = (0..<8).map { ChatMessage(role: .user, content: "Message \($0)") }
        var history = MobileAgentHistory(messages: Array(messages[0...2]))
        history.apply(Array(messages[6...7]), hasMore: true)
        XCTAssertEqual(history.messages, Array(messages[0...2]) + Array(messages[6...7]))
        XCTAssertEqual(history.nextPageBefore, messages[6].id)

        history.apply(Array(messages[3...5]), hasMore: true, before: messages[6].id)
        XCTAssertEqual(history.messages, messages)
        XCTAssertEqual(history.nextPageBefore, messages[3].id)
        history.apply([], hasMore: false, before: messages[6].id)
        XCTAssertEqual(history.nextPageBefore, messages[3].id)
        history.apply(Array(messages[0...2]), hasMore: false, before: messages[3].id)
        XCTAssertEqual(history.messages, messages)
        XCTAssertNil(history.nextPageBefore)

        var edited = messages[6]
        edited.content = "Updated by the Mac"
        history.apply([edited, messages[7]], hasMore: true)
        XCTAssertEqual(history.messages, Array(messages[..<6]) + [edited, messages[7]])
        XCTAssertNil(history.nextPageBefore)
        history.apply([], hasMore: false)
        XCTAssertEqual(history.messages.count, 8)
    }

    func testSavedHistoryIsScopedToPeerAndSessionAndRemovedOnUnpair() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = MobileAgentHistoryCache(root: root)
        let message = ChatMessage(role: .user, content: "Last visit")
        cache.save(MobileAgentHistory(messages: [message]), peer: "a", session: "shared/thread")
        cache.save(MobileAgentHistory(), peer: "b", session: "shared/thread")
        let restored = await cache.load(MobileAgentHistory.self, peer: "a", session: "shared/thread")
        let otherThread = await cache.load(MobileAgentHistory.self, peer: "a", session: "another")
        XCTAssertEqual(restored?.messages, [message])
        XCTAssertNil(otherThread)
        cache.prune(keeping: ["b"])
        let removed = await cache.load(MobileAgentHistory.self, peer: "a", session: "shared/thread")
        let retained = await cache.load(MobileAgentHistory.self, peer: "b", session: "shared/thread")
        XCTAssertNil(removed)
        XCTAssertEqual(retained?.messages, [])
    }

    @MainActor
    func testConversationShowsTextFromMixedMessagesAndOmitsToolOnlyRows() {
        let tool = MessageBlock.toolCall(ToolCall(id: "read", name: "Read", input: [:]))
        let question = ChatMessage(role: .user, content: "How is it going?")
        let hidden = ChatMessage(role: .assistant, blocks: [tool], isStreaming: true)
        let reply = ChatMessage(role: .assistant, blocks: [.text("Nearly done"), tool])
        let rows = ChatTranscriptListItem.items(for: [question, hidden, reply], agentConversation: true)
        XCTAssertEqual(rows.count, 2)
        guard case .message(let visible) = rows.last?.kind else { return XCTFail("Missing reply") }
        XCTAssertEqual(visible.id, reply.id)
        XCTAssertEqual(visible.content, "Nearly done")
        XCTAssertTrue(visible.toolCalls.isEmpty)
        XCTAssertEqual(reply.toolCalls.count, 1)
    }
}
