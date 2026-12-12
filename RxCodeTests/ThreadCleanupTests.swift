import RxCodeCore
import XCTest
@testable import RxCode

@MainActor
final class ThreadCleanupTests: XCTestCase {
    func testCleanupHookOnlyTrashesIdleManagedFoldersAfterSuccessfulStop() async throws {
        let app = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let project = Project(name: "Example", path: "/Users/example/repo")
        let key = UUID().uuidString
        let turn = UUID()
        let users = (0..<4).map { _ in ChatMessage(role: .user, content: "Build") }
        let folders = users.map { ThreadTemporaryFiles().workspace(for: $0.id) }
        defer { for folder in folders { try? FileManager.default.removeItem(at: folder) } }
        for folder in folders { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false) }
        app.projects = [project, Project(name: "Protected", path: folders[2].path)]
        app.updateState(key) {
            $0.messages = Array(users.prefix(3))
            $0.lastTurnID = turn
        }
        app.updateState("other") {
            $0.messages = [users[1], users[3]]
            $0.isStreaming = true
        }
        let action = HookAction.clearThreadTemporaryFiles
        let profile = HookProfile(projectId: project.id, name: action.displayName,
                                  trigger: try XCTUnwrap(action.fixedTrigger), action: action)
        XCTAssertEqual(profile.trigger, .afterSessionStop)
        XCTAssertEqual(try JSONDecoder().decode(HookProfile.self, from: JSONEncoder().encode(profile)), profile)
        let manager = HookManager(controller: app.hookController)
        manager.register(try XCTUnwrap(app.hookManager.hooks.first { $0 is ThreadCleanupHook }))
        func stop(_ reason: SessionEndReason = .completed, error: Bool = false, queued: Bool = false) async {
            _ = await manager.dispatchAfterSessionEnd(SessionEndPayload(
                project: project, sessionKey: key, sessionId: "provider-id", reason: reason,
                turnDidError: error, lastAssistantText: "", hasQueuedFollowups: queued, deliveryID: turn.uuidString
            ))
        }

        var disabled = profile
        disabled.enabled = false
        app.hookProfilesByProject[project.id] = [disabled]
        await stop()
        app.hookProfilesByProject[project.id] = [profile]
        await stop(.cancelled)
        await stop(error: true)
        await stop(queued: true)
        app.updateState(key) { $0.liveBackgroundTaskIds = ["build"] }
        await stop()
        app.updateState(key) {
            $0.liveBackgroundTaskIds = []
            $0.lastTurnID = UUID()
        }
        await stop()
        XCTAssertTrue(folders.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertEqual(app.sessionStates[key]?.messages.count, 3)

        app.updateState(key) { $0.lastTurnID = turn }
        await stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: folders[0].path))
        XCTAssertTrue(folders.dropFirst().allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        await stop()
        let cards = app.threadStore.loadHookCards(sessionId: key)
        XCTAssertEqual(cards.count, 1)
        XCTAssertEqual(cards.first?.result, "Moved 1 scratch folder to Trash.")
    }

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

extension ThreadCleanupTests {
    func testSettingsListsSavedAndLiveThreadsAndRechecksActivity() async throws {
        let storage = MockAppStatePersistence()
        let state = AppState(persistence: storage, startBackgroundServices: false)
        state.isInitialized = true
        let project = Project(name: "Example", path: "/Users/example/repo")
        state.projects = [project]
        let users = (0..<4).map { _ in ChatMessage(role: .user, content: "Build") }
        let folders = users.map { ThreadTemporaryFiles().workspace(for: $0.id) }
        defer { for folder in folders { try? FileManager.default.removeItem(at: folder) } }
        for folder in folders { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false) }
        let saved = ChatSession(id: "saved", projectId: project.id, title: "Saved", messages: Array(users.prefix(2)))
        let live = ChatSession(id: "live", projectId: project.id, title: "Live", messages: [users[2]])
        state.allSessionSummaries = [saved.summary, live.summary]
        await storage.stubFullSession(saved)
        state.updateState(live.id) { $0.messages = live.messages }
        state.updateState("busy") {
            $0.messages = [users[3]]
            $0.liveBackgroundTaskIds = ["build"]
        }
        let catalog = await SettingsThreadCleanup(states: [state])
        let rows = await catalog.scan { _, _ in }
        XCTAssertEqual(rows.map(\.title), ["Saved", "Live"])
        XCTAssertEqual(rows.map(\.items.count), [2, 1])
        XCTAssertNil(state.sessionStates[saved.id])
        state.updateState(live.id) { $0.isStreaming = true }
        state.updateState("busy") { $0.messages.append(contentsOf: saved.messages) }
        let deleted = await catalog.delete(rows)
        XCTAssertTrue(deleted.isEmpty)
        XCTAssertTrue(folders.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
    }

    func testSettingsClearsOnlyConfirmedItemsAndSkipsReplacements() async throws {
        let state = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        state.isInitialized = true
        let users = (0..<3).map { _ in ChatMessage(role: .user, content: "Build") }
        let folders = users.map { ThreadTemporaryFiles().workspace(for: $0.id) }
        defer { for folder in folders { try? FileManager.default.removeItem(at: folder) } }
        for (index, folder) in folders.enumerated() {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            state.updateState("thread-\(index)") { $0.messages = [users[index]] }
        }
        let catalog = await SettingsThreadCleanup(states: [state])
        let rows = await catalog.scan { _, _ in }
        XCTAssertEqual(rows.count, 3)
        let first = try XCTUnwrap(rows.first { $0.id.session == "thread-0" })
        let one = await catalog.delete([first])
        XCTAssertEqual(one, Set(first.items.map(\.id)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folders[0].path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folders[1].path))
        try FileManager.default.removeItem(at: folders[2])
        try FileManager.default.createDirectory(at: folders[2], withIntermediateDirectories: false)
        let all = await catalog.delete(rows)
        XCTAssertEqual(all.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folders[1].path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folders[2].path))
    }
}
