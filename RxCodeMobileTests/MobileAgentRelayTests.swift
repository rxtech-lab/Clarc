import RxCodeCore
import RxCodeSync
import XCTest
@testable import RxCodeMobile

@MainActor
final class MobileAgentRelayTests: XCTestCase {
    func testOnlyVisibleSupportedAgentChatCanSelectRelayStream() {
        XCTAssertNotNil(target(visible: true, supported: true))
        XCTAssertNil(target(visible: false, supported: true))
        XCTAssertNil(target(visible: true, supported: false))
        XCTAssertNil(target(visible: true, supported: true, account: nil))
        XCTAssertNil(target(visible: true, supported: true, producerAccount: "another-account"))
        XCTAssertNil(target(visible: true, supported: true, peer: ""))
        XCTAssertNil(target(visible: true, supported: true, session: MobileDraftSessionID.make(projectID: UUID())))
    }

    func testReplayUsesFIFOVersionsWithoutReplacingNewerLiveMessage() {
        let earlier = ChatMessage(role: .user, content: "First", timestamp: Date(timeIntervalSince1970: 1))
        let draft = ChatMessage(role: .assistant, content: "Par", isStreaming: true, timestamp: Date(timeIntervalSince1970: 2))
        var reply = draft
        reply.content = "Complete"
        reply.isStreaming = false
        reply.isResponseComplete = true

        let first = entry(earlier, revision: 1)
        let second = entry(draft, revision: 2)
        let final = entry(reply, revision: 3, kind: .messageUpdated)
        var history = MobileAgentRelayHistory(messageRevisions: [reply.id: 3])
        var messages = [reply]
        history.apply(page([first, second, final]), session: "agent-session", messages: &messages)
        history.apply(page([first, second, final]), session: "agent-session", messages: &messages)

        XCTAssertEqual(messages, [earlier, reply])
        XCTAssertEqual(history.cursor, final.cursor)
        XCTAssertEqual(history.messageRevisions, [earlier.id: 1, reply.id: 3])
    }

    func testQueuedCompletionCannotRollBackANewerLiveTurn() {
        let finish = AgentRelayEntry(id: UUID(), cursor: "finished",
            update: .init(sessionID: "agent-session", kind: .statusChanged, isStreaming: false, agentRelayRevision: 3))
        var history = MobileAgentRelayHistory(snapshotRevision: 1)
        var messages: [ChatMessage] = []
        XCTAssertTrue(history.apply(page([finish]), session: "agent-session", messages: &messages))

        XCTAssertTrue(history.acceptStreamingRevision(4))
        XCTAssertFalse(history.apply(page([finish]), session: "agent-session", messages: &messages))
    }

    func testCheckpointSurvivesReopenAndRejectsPreviousSubscriptionAfterSwitch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = MobileAgentHistoryCache(root: root)
        let selected = try XCTUnwrap(target(visible: true, supported: true))
        let state = makeState(cache, selected)
        let baseline = ChatMessage(role: .user, content: "Before disconnect")
        let offline = ChatMessage(role: .assistant, content: "While the phone was offline")
        await state.restoreThreadHistory(session: selected.session, peer: selected.peer)
        state.applyThreadHistoryPage([baseline], hasMore: false, session: selected.session, agentRelayRevision: 1)

        let subscription = try XCTUnwrap(state.agentRelaySubscription)
        let queued = entry(offline, revision: 2)
        XCTAssertTrue(state.applyAgentRelayPage(page([queued]), to: subscription))
        XCTAssertTrue(state.hasActiveAgentRelayReplay)
        XCTAssertEqual(state.messages(sessionID: selected.session), [baseline, offline])

        let reopened = makeState(cache, selected)
        await reopened.restoreThreadHistory(session: selected.session, peer: selected.peer)
        XCTAssertEqual(reopened.messages(sessionID: selected.session), [baseline, offline])
        XCTAssertEqual(reopened.agentRelayHistory[selected.session]?.cursor, queued.cursor)
        XCTAssertEqual(reopened.agentRelayHistory[selected.session]?.snapshotRevision, 1)
        let reopenedSubscription = try XCTUnwrap(reopened.agentRelaySubscription)
        XCTAssertTrue(reopened.applyAgentRelayPage(page([queued]), to: reopenedSubscription))
        XCTAssertEqual(reopened.messages(sessionID: selected.session), [baseline, offline])

        reopened.activeSessionID = "project-chat"
        XCTAssertFalse(reopened.hasActiveAgentRelayReplay)
        XCTAssertFalse(reopened.applyAgentRelayPage(page([entry(ChatMessage(role: .user, content: "Late"), revision: 3)]),
                                                    to: reopenedSubscription))
        XCTAssertEqual(reopened.messages(sessionID: selected.session), [baseline, offline])
    }

    func testGapAndProducerRepairMarkerRequestFreshBaseline() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let selected = try XCTUnwrap(target(visible: true, supported: true))
        let state = makeState(MobileAgentHistoryCache(root: root), selected)
        await state.restoreThreadHistory(session: selected.session, peer: selected.peer)
        let subscription = try XCTUnwrap(state.agentRelaySubscription)

        let cached = ChatMessage(role: .user, content: "Cached")
        state.applyThreadHistoryPage([cached], hasMore: false, session: selected.session, agentRelayRevision: 1)
        let afterGap = ChatMessage(role: .assistant, content: "Retained")
        let saved = entry(afterGap, revision: 3)
        XCTAssertTrue(state.applyAgentRelayPage(.init(entries: [saved], cursor: saved.cursor, gap: true), to: subscription))
        XCTAssertFalse(state.hasActiveAgentRelayReplay)
        XCTAssertEqual(state.messages(sessionID: selected.session), [cached, afterGap])

        let missing = ChatMessage(role: .user, content: "Pruned")
        state.applyThreadHistoryPage([cached, missing, afterGap], hasMore: false, session: selected.session, agentRelayRevision: 3)
        XCTAssertTrue(state.hasActiveAgentRelayReplay)
        XCTAssertEqual(state.messages(sessionID: selected.session), [cached, missing, afterGap])

        let marker = AgentRelayEntry(id: UUID(), cursor: "barrier",
            update: .init(sessionID: selected.session, kind: .statusChanged, agentRelayRevision: 4),
            requiresSnapshot: true)
        XCTAssertTrue(state.applyAgentRelayPage(page([marker]), to: subscription))
        XCTAssertFalse(state.hasActiveAgentRelayReplay)
        XCTAssertEqual(state.agentRelayHistory[selected.session]?.cursor, "barrier")

        state.applyThreadHistoryPage([cached, missing, afterGap], hasMore: false, session: selected.session, agentRelayRevision: 3)
        XCTAssertFalse(state.hasActiveAgentRelayReplay)
        state.applyThreadHistoryPage([cached, missing, afterGap], hasMore: false, session: selected.session, agentRelayRevision: 4)
        XCTAssertTrue(state.hasActiveAgentRelayReplay)
        XCTAssertTrue(state.applyAgentRelayPage(page([marker]), to: subscription))
        XCTAssertTrue(state.hasActiveAgentRelayReplay)
    }

    func testCheckpointDoesNotCrossAccountOrRelay() throws {
        let original = try XCTUnwrap(target(visible: true, supported: true))
        let other = try XCTUnwrap(target(visible: true, supported: true, account: "other"))
        var history = MobileAgentRelayHistory()
        history.select(original)
        history.cursor = "last-event"
        history.snapshotRevision = 4
        XCTAssertTrue(history.canResume)

        history.select(other)
        XCTAssertNil(history.cursor)
        XCTAssertFalse(history.canResume)
    }

    private func target(visible: Bool, supported: Bool, account: String? = "account", producerAccount: String? = nil,
                        peer: String = "paired-mac", session: String = "agent-session") -> MobileAgentRelayTarget? {
        MobileAgentRelayTarget(session: session, peer: peer, account: account,
            producerAccountTag: (producerAccount ?? account).map(AgentRelayAccount.tag(for:)), relayURL: URL(string: "wss://relaycode.rxlab.app/ws")!, isVisibleAgentChat: visible, supportsRelay: supported)
    }

    private func entry(_ message: ChatMessage, revision: UInt64,
                       kind: SessionUpdatePayload.Kind = .messageAppended) -> AgentRelayEntry {
        AgentRelayEntry(id: UUID(), cursor: "cursor-\(revision)",
            update: .init(sessionID: "agent-session", kind: kind, message: message, agentRelayRevision: revision))
    }

    private func page(_ entries: [AgentRelayEntry]) -> AgentRelayPage {
        AgentRelayPage(entries: entries, cursor: entries.last?.cursor ?? "", gap: false)
    }

    private func makeState(_ cache: MobileAgentHistoryCache, _ target: MobileAgentRelayTarget) -> MobileAppState {
        let state = MobileAppState(agentHistoryCache: cache)
        state.isPaired = true
        state.pairedDesktopPubkey = target.peer
        state.relayURL = target.relayURL
        state.activeSessionID = target.session
        state.agentHub.agentRelayAccountTag = target.accountTag
        state.agentRelaySubscription = .init(target: target)
        var history = MobileAgentRelayHistory()
        history.select(target)
        state.agentRelayHistory[target.session] = history
        return state
    }
}
