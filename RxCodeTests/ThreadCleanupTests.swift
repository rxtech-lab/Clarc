import RxCodeCore
import XCTest
@testable import RxCode

@MainActor
final class ThreadCleanupTests: XCTestCase {
    func testCleanupRequiresLiveThreadSelectionAndConfirmation() async throws {
        let state = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let user = ChatMessage(role: .user, content: "Build")
        let folder = ThreadTemporaryFiles().workspace(for: user.id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        state.sessionIdRedirect["pending-test"] = "test"
        state.updateState("test") {
            $0.messages = [user, ChatMessage(role: .assistant)]
            $0.isStreaming = true
            $0.activeStreamId = UUID()
        }
        XCTAssertNil(state.cleanupScope(for: "test"))
        let listing = try await state.ideHandleToolCall(name: "ide__list_thread_temp_files", arguments: .object([:]), sessionKey: "pending-test")
        let text = try XCTUnwrap(listing["content"]?[0]?["text"]?.stringValue)
        let result = try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
        XCTAssertEqual(result["items"]?[0]?["path"]?.stringValue, folder.path)
        let id = try XCTUnwrap(result["items"]?[0]?["id"]?.stringValue)
        for args: JSONValue in [.object(["ids": .array([.string(folder.path)])]),
                                .object(["ids": .array([.string(id)]), "session_id": .string("other")])] {
            do {
                _ = try await state.ideHandleToolCall(name: "ide__clean_thread_temp_files", arguments: args, sessionKey: "test")
                XCTFail("Untrusted request accepted")
            } catch IDEToolError.invalidArguments { }
        }
        XCTAssertTrue(state.agentPrompts.confirmations.isEmpty)
        let request = Task {
            try await state.ideHandleToolCall(
                name: "ide__clean_thread_temp_files", arguments: .object(["ids": .array([.string(id)])]), sessionKey: "pending-test"
            )
        }
        defer { request.cancel() }
        for _ in 0..<100 where state.agentPrompts.confirmations.isEmpty {
            try await Task.sleep(for: .milliseconds(20))
        }
        let prompt = try XCTUnwrap(state.agentPrompts.confirmations.first)
        XCTAssertTrue(prompt.request.isDestructive)
        XCTAssertTrue(prompt.request.message?.contains(folder.path) == true)
        state.resolveAgentConfirmation(id: prompt.id, confirmed: false)
        let cancelled = try await request.value
        XCTAssertTrue(cancelled["content"]?[0]?["text"]?.stringValue?.contains("cancelled") == true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path))
        state.updateState("test") { $0.isStreaming = false }
        XCTAssertNotNil(state.cleanupScope(for: "test"))
    }
}
