import Foundation
import RxCodeCore
import XCTest
@testable import RxCodeMobile

@MainActor
final class FlowcyConversationTests: XCTestCase {
    @MainActor
    private final class MockOutcomeTransport: FlowcyOutcomeTransport {
        var pending: [FlowcyJobOutcome] = []
        var failAckCount = 0
        var acknowledgedIDs: [UUID] = []
        var cancelledRequestIDs: [UUID] = []

        func fetchPendingOutcomes(accountID: String) async throws -> [FlowcyJobOutcome] {
            pending.filter { $0.accountID == accountID }
        }

        func acknowledgeOutcome(id: UUID, accountID: String, conversationID: UUID) async throws {
            if failAckCount > 0 {
                failAckCount -= 1
                throw URLError(.networkConnectionLost)
            }
            acknowledgedIDs.append(id)
            pending.removeAll { $0.id == id }
        }

        func cancelRequest(requestID: UUID, accountID: String, conversationID: UUID) async throws {
            cancelledRequestIDs.append(requestID)
        }
    }

    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("flowcy-conv-\(UUID().uuidString)")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeState(transport: MockOutcomeTransport) -> FlowcyAgentState {
        let api = FlowcyAPI(baseURL: URL(string: "https://example.invalid")!, token: { _ in "test" })
        return FlowcyAgentState(api: api, outcomeTransport: transport, storageDirectory: root)
    }

    func testLegacyV1StoreMigratesToStableConversationID() throws {
        let accountID = "acct-migrate-1"
        let encodedName = Data(accountID.utf8).base64EncodedString().replacingOccurrences(of: "/", with: "_")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let legacyFile = root.appendingPathComponent(encodedName + ".json")

        struct Legacy: Codable {
            let messages: [FlowcyChatMessage]
            let history: [JSONValue]
            let selectedModelID: String?
        }
        let legacy = Legacy(
            messages: [FlowcyChatMessage(role: "user", text: "Status of Alpha?")],
            history: [.object(["role": .string("user"), "content": .string("Status of Alpha?")])],
            selectedModelID: "claude-sonnet"
        )
        try JSONEncoder().encode(legacy).write(to: legacyFile)

        let transport = MockOutcomeTransport()
        let first = makeState(transport: transport)
        first.restore(accountID: accountID)

        let expectedID = FlowcyConversation.migratedID(forAccount: accountID)
        XCTAssertEqual(first.activeConversationID, expectedID)
        XCTAssertEqual(first.conversations.count, 1)
        XCTAssertEqual(first.messages.map(\.text), ["Status of Alpha?"])
        XCTAssertEqual(first.selectedModelID, "claude-sonnet")

        // Restoring again preserves the exact same stable conversation ID from v2 storage.
        let second = makeState(transport: transport)
        second.restore(accountID: accountID)
        XCTAssertEqual(second.activeConversationID, expectedID)
        XCTAssertEqual(second.messages.map(\.text), ["Status of Alpha?"])
    }

    func testNewChatLeavesEarlierConversationAccessibleAndRoutesOutcomeOnlyToOrigin() async throws {
        let accountID = "acct-multi"
        let transport = MockOutcomeTransport()
        let state = makeState(transport: transport)
        state.restore(accountID: accountID)

        let chatA = state.activeConversationID
        let reqA = try XCTUnwrap(state.registerPendingRequest(conversationID: chatA, jobID: "job-1", prompt: "Check deploy"))

        // User starts a brand new chat B while request A is still pending.
        let chatB = state.newChat()
        XCTAssertNotEqual(chatA, chatB)
        XCTAssertEqual(state.conversations.count, 2)
        XCTAssertTrue(state.messages.isEmpty)

        // Outcome for chat A arrives while user is viewing chat B.
        let outcome = FlowcyJobOutcome(
            accountID: accountID,
            conversationID: chatA,
            requestID: reqA.id,
            jobID: "job-1",
            kind: .result,
            text: "Deploy succeeded on staging."
        )
        transport.pending = [outcome]
        await state.syncPendingOutcomes()

        // Chat B stays completely untouched; chat A received the reply once.
        XCTAssertTrue(state.messages.isEmpty)
        XCTAssertEqual(state.conversation(id: chatB)?.messages.count, 0)
        XCTAssertEqual(state.conversation(id: chatA)?.messages.map(\.text), ["Deploy succeeded on staging."])
        XCTAssertEqual(state.conversation(id: chatA)?.pendingRequests.first?.state, .completed)

        // Switching back to chat A shows the saved reply.
        state.selectConversation(chatA)
        XCTAssertEqual(state.messages.map(\.text), ["Deploy succeeded on staging."])
    }

    func testInterruptedAckReplaySavesOutcomeOnceAndAcknowledgesOnRetry() async throws {
        let accountID = "acct-replay"
        let transport = MockOutcomeTransport()
        let state = makeState(transport: transport)
        state.restore(accountID: accountID)

        let chatA = state.activeConversationID
        let req = try XCTUnwrap(state.registerPendingRequest(conversationID: chatA, jobID: "job-replay", prompt: "Run audit"))
        let outcome = FlowcyJobOutcome(
            accountID: accountID,
            conversationID: chatA,
            requestID: req.id,
            jobID: "job-replay",
            kind: .result,
            text: "Audit passed with 0 issues."
        )

        // First reconnect: save succeeds, ack fails (simulating disconnect right after saving).
        transport.pending = [outcome]
        transport.failAckCount = 1
        await state.syncPendingOutcomes()

        XCTAssertEqual(state.messages.map(\.text), ["Audit passed with 0 issues."])
        XCTAssertTrue(transport.acknowledgedIDs.isEmpty)

        // Reopen from disk and reconnect: server replays the exact same outcome.
        let reopened = makeState(transport: transport)
        reopened.restore(accountID: accountID)
        await reopened.syncPendingOutcomes()

        XCTAssertEqual(reopened.messages.count, 1, "Replay must recognize saved outcome ID and not duplicate")
        XCTAssertEqual(reopened.messages.first?.id, outcome.id)
        XCTAssertEqual(transport.acknowledgedIDs, [outcome.id])
    }

    func testUnchangedStatusUpdateIsSuppressedAndCancelledRequestRejectsLateResult() async throws {
        let accountID = "acct-cancel"
        let transport = MockOutcomeTransport()
        let state = makeState(transport: transport)
        state.restore(accountID: accountID)

        let chatA = state.activeConversationID
        let req = try XCTUnwrap(state.registerPendingRequest(conversationID: chatA, jobID: "job-2", prompt: "Watch CI"))

        let status1 = FlowcyJobOutcome(
            accountID: accountID, conversationID: chatA, requestID: req.id,
            kind: .statusUpdate, text: "Waiting on CI checks..."
        )
        let status2 = FlowcyJobOutcome(
            accountID: accountID, conversationID: chatA, requestID: req.id,
            kind: .statusUpdate, text: "  Waiting on CI checks...  "
        )
        transport.pending = [status1, status2]
        await state.syncPendingOutcomes()
        XCTAssertEqual(state.messages.count, 1, "Repeated unchanged status update must be suppressed")

        // Cancel the request; a late result must never reopen it or add a message.
        state.cancelRequest(req.id, in: chatA)
        let lateResult = FlowcyJobOutcome(
            accountID: accountID, conversationID: chatA, requestID: req.id,
            kind: .result, text: "Late CI result"
        )
        transport.pending = [lateResult]
        await state.syncPendingOutcomes()

        XCTAssertEqual(state.messages.count, 1)
        XCTAssertEqual(state.conversation(id: chatA)?.pendingRequests.first?.state, .cancelled)
        XCTAssertTrue(transport.acknowledgedIDs.contains(lateResult.id))
    }

    func testShowUIEmptyProseDerivesPlainTextSummary() throws {
        let card = ProjectProgressCardRecord(
            projectID: "proj-1",
            projectName: "Shop",
            subtitle: "2 threads active",
            completedTasks: 3,
            totalTasks: 5,
            activeThread: .init(id: "t-1", title: "Checkout fix", status: "In progress")
        )
        let built = card.build()
        let specValue = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(built.spec))
        let call = ToolCall(
            id: "call-1",
            name: JSONUITool.flowcyName,
            input: [
                "title": .string(built.title),
                "spec": specValue,
                "summary": .string(built.summary),
            ]
        )
        let resolved = FlowcyAgentState.resolvedOutcomeText(text: "", toolCalls: [call])
        XCTAssertTrue(resolved.contains("Shop"))
        XCTAssertTrue(resolved.contains("3 of 5"))
    }
}
