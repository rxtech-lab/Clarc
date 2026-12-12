import AppKit
import RxCodeChatKit
import RxCodeCore
import SwiftUI
import ViewInspector
import XCTest
@testable import RxCode

@MainActor
final class GitPullConflictTests: XCTestCase {
    func testRepairSheetShowsTheFailedCommandAndSendsTheSameDiagnostics() async throws {
        let repo = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: repo) }
        try await initializeDivergedBranches(repo, fileCount: 1)
        let store = GitWorkflowStore(root: repo.path)
        await store.reload()
        let state = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        state.projects = [Project(name: "Repair checkout", path: repo.path)]
        state.setDefaultAgentProvider(.codex)
        let backend = MockAgentBackend(provider: .codex)
        state.agentBackendOverrides[.codex] = backend
        let sessionID = UUID().uuidString
        await backend.enqueueScript([.systemInit(sessionId: sessionID), .result(sessionId: sessionID)], forCwd: repo.path)
        let window = showPullSheet(store: store, state: state, height: 700)
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            window.orderOut(nil)
        }
        for title in [String(localized: "Pull"), String(localized: "Fix with Agent"), String(localized: "Start Repair")] {
            let button = try await waitForButton(title, in: window)
            XCTAssertEqual(button.accessibilityPerformPress?(), true, title)
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while state.sessionStates[sessionID] == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        await state.sessionStates[sessionID]?.streamTask?.value
        let requests = await backend.receivedRequests
        let message = try XCTUnwrap(state.sessionStates[sessionID]?.messages.first { $0.role == .user }?.content)
        XCTAssertTrue(message.contains("git pull --ff-only (exit "))
        XCTAssertTrue(message.contains("Branch: main"))
        XCTAssertTrue(message.contains("fatal:"))
        XCTAssertTrue(try XCTUnwrap(requests.first).prompt.contains(message))

        try await Task.sleep(for: .milliseconds(350))
        if let expand = button("Show more", in: window.attachedSheet) {
            _ = expand.accessibilityPerformPress?()
            try await Task.sleep(for: .milliseconds(300))
        }
        let sheet = try XCTUnwrap(window.attachedSheet)
        let content = try XCTUnwrap(sheet.contentView)
        let view = content.superview ?? content
        view.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = "Git repair conversation"
        attachment.lifetime = .keepAlways
        add(attachment)
        let close = try await waitForButton(String(localized: "Close"), in: window)
        let closeFrame = try XCTUnwrap(close.accessibilityFrame?())
        XCTAssertLessThan(sheet.frame.maxY - closeFrame.midY, 56)
        XCTAssertEqual(close.accessibilityPerformPress?(), true)
        _ = try await waitForButton(String(localized: "Pull"), in: window)
    }

    func testLongConflictScrollsInsideThePullSheetAndKeepsItsActionsReachable() async throws {
        let repo = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: repo) }
        try await initializeDivergedBranches(repo, fileCount: 80)

        let store = GitWorkflowStore(root: repo.path)
        await store.reload()
        let state = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        state.projects = [Project(name: "Pull checkout", path: repo.path)]
        var fixCount = 0
        let window = showPullSheet(store: store, state: state, height: 560)
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            window.orderOut(nil)
        }
        let pull = String(localized: "Pull")
        let ok = String(localized: "OK")
        let fix = String(localized: "Fix with Agent")
        let startRepair = String(localized: "Start Repair")
        let back = String(localized: "Back")
        func press(_ title: String) async throws {
            let button = try await waitForButton(title, in: window)
            XCTAssertEqual(button.accessibilityPerformPress?(), true, title)
        }
        try await press(pull)
        _ = try await waitForButton(ok, in: window)
        XCTAssertFalse(store.snapshot.hasUnmergedFiles)
        try await press(fix)
        _ = try await waitForButton(startRepair, in: window)
        XCTAssertTrue(state.allSessionSummaries.isEmpty)
        try await press(back)
        try await press(ok)
        try await press(String(localized: "Merge"))
        try await press(pull)

        let agentButton = try await waitForButton(fix, in: window)
        let okButton = try await waitForButton(ok, in: window)
        XCTAssertTrue(store.snapshot.hasUnmergedFiles)
        let sheet = try XCTUnwrap(window.attachedSheet)
        let content = try XCTUnwrap(sheet.contentView)
        content.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(scrollView(in: content))
        let document = try XCTUnwrap(scroll.documentView)
        XCTAssertLessThan(sheet.frame.height, window.frame.height)
        XCTAssertLessThan(sheet.frame.width, window.frame.width)
        XCTAssertGreaterThan(document.bounds.height, scroll.contentView.bounds.height)
        let agentFrame = try XCTUnwrap(agentButton.accessibilityFrame?())
        let okFrame = try XCTUnwrap(okButton.accessibilityFrame?())
        XCTAssertTrue(sheet.frame.contains(agentFrame))
        XCTAssertTrue(sheet.frame.contains(okFrame))
        scroll.contentView.scroll(to: CGPoint(x: 0, y: document.bounds.height - scroll.contentView.bounds.height))
        scroll.reflectScrolledClipView(scroll.contentView)
        XCTAssertGreaterThan(scroll.contentView.bounds.minY, 0)
        XCTAssertEqual(agentButton.accessibilityFrame?(), agentFrame)
        XCTAssertEqual(okButton.accessibilityFrame?(), okFrame)
        try await press(fix)
        _ = try await waitForButton(startRepair, in: window)
        try await press(back)
        try await press(ok)

        let banner = GitPendingOperationBanner(store: store) { fixCount += 1 }
        try banner.inspect().find(button: fix).tap()
        XCTAssertEqual(fixCount, 1)
        try await git("checkout", "--ours", "--", ".", at: repo)
        try await git("add", "--update", at: repo)
        await store.reload()
        XCTAssertEqual(store.snapshot.pendingOperation, .merge)
        XCTAssertFalse(store.snapshot.hasUnmergedFiles)
        XCTAssertThrowsError(try banner.inspect().find(button: fix))
    }

    func testConflictResolutionRunsInTheConflictedWorktreeDuringAPullRebase() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let main = directory.appending(path: "main")
        let linked = directory.appending(path: "linked checkout")
        defer { try? FileManager.default.removeItem(at: directory) }
        try await initialize(main)
        try await git("worktree", "add", "-b", "topic", linked.path, at: main)
        try await commit("upstream", at: main)
        try await commit("topic", at: linked)
        try await git("branch", "--set-upstream-to=main", at: linked)
        let failure = await GitWorkflow.pull(.rebase, at: linked.path)
        XCTAssertNotNil(failure)
        let store = GitWorkflowStore(root: linked.path)
        await store.reload()
        XCTAssertTrue(store.snapshot.hasUnmergedFiles)
        XCTAssertEqual(store.snapshot.pendingOperation, .rebase)
        XCTAssertNil(store.snapshot.currentBranch)

        let state = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let project = Project(name: "Main checkout", path: main.path)
        state.projects = [project]
        state.selectedAgentProvider = .codex
        let backend = MockAgentBackend(provider: .codex)
        state.agentBackendOverrides[.codex] = backend
        let sessionID = UUID().uuidString
        await backend.enqueueScript([.systemInit(sessionId: sessionID), .result(sessionId: sessionID)], forCwd: linked.path)
        let model = try XCTUnwrap(AppState.availableCodexModels(state.codexModels).first)
        let window = WindowState()
        try await store.startRepair(failure: nil, model: model, project: project, using: state, in: window)
        await state.sessionStates[try XCTUnwrap(window.currentSessionId)]?.streamTask?.value
        XCTAssertEqual(window.currentSessionId, sessionID)
        let requests = await backend.receivedRequests
        XCTAssertEqual(requests.map(\.cwd), [linked.path])
        XCTAssertTrue(requests.first?.prompt.contains("stage only the resolved files") == true)
        XCTAssertTrue(requests.first?.prompt.contains("In progress: git rebase") == true)
        XCTAssertTrue(requests.first?.prompt.contains("Unmerged files:\nconflicted-file-0.txt") == true)
        let summary = try XCTUnwrap(state.allSessionSummaries.first { $0.id == sessionID })
        XCTAssertEqual(summary.projectId, project.id)
        XCTAssertEqual(summary.worktreePath, linked.path)
        XCTAssertEqual(summary.permissionMode, .auto)
        XCTAssertTrue(summary.isArchived)
        XCTAssertNotNil(summary.archivedAt)
        XCTAssertTrue(HistoryListView.filteredSummaries(
            from: state.allSessionSummaries, projectId: project.id, showArchived: false
        ).isEmpty)

        try Data("resolved".utf8).write(to: linked.appending(path: "conflicted-file-0.txt"))
        try await git("add", "conflicted-file-0.txt", at: linked)
        do {
            try await store.startRepair(failure: nil, model: model, project: project, using: state, in: WindowState())
            XCTFail("A resolved index started another agent.")
        } catch AppError.streamFailed {
            let count = await backend.receivedRequests.count
            XCTAssertEqual(count, 1)
        }
    }

    func testNonConflictRepairUsesTheSelectedModelAndRoutesQuestionsToItsChat() async throws {
        let repo = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: repo) }
        try await initialize(repo)
        let project = Project(name: "Repair checkout", path: repo.path)
        let store = GitWorkflowStore(root: repo.path, projectID: project.id)
        let state = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        state.projects = [project]
        state.selectedAgentProvider = .claudeCode
        let backend = MockAgentBackend(provider: .codex)
        state.agentBackendOverrides[.codex] = backend
        let model = try XCTUnwrap(AppState.availableCodexModels(state.codexModels).last)
        let sessionID = UUID().uuidString
        let finish = AsyncStream<Void>.makeStream()
        defer { finish.continuation.finish() }
        await backend.enqueueScript([
            .systemInit(sessionId: sessionID),
            MockAgentBackend.Step(delay: 0, event: .assistant(AssistantMessage(role: "assistant", content: [
                .toolUse(id: "status", name: "Bash", input: ["command": .string("git status --short")]),
            ]))),
            .result(sessionId: sessionID, sideEffect: {
                for await _ in finish.stream {}
            }),
        ], forCwd: repo.path)

        let bridge = ChatBridge()
        let window = WindowState()
        state.setupChatBridge(bridge, for: window)
        let failure = GitOperationFailure(output: "Rejected https://test-user:test-secret@example.test/repo", operation: "Push")
        try await store.startRepair(failure: failure, model: model, project: project, using: state, in: window)
        let pendingID = try XCTUnwrap(window.currentSessionId)
        if pendingID != sessionID {
            _ = await state.awaitSessionRename(pendingKey: pendingID, timeout: 5)
        }
        XCTAssertEqual(window.currentSessionId, sessionID)
        let requests = await backend.receivedRequests
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(request.model, model.id)
        XCTAssertEqual(request.permissionMode, .auto)
        XCTAssertEqual(HistoryListView.filteredSummaries(
            from: state.allSessionSummaries, projectId: project.id, showArchived: true
        ).map(\.id), [sessionID])
        XCTAssertEqual(request.cwd, repo.path)
        XCTAssertTrue(request.prompt.contains("Rejected https://example.test/repo"))
        XCTAssertFalse(request.prompt.contains("test-secret"))
        let message = try XCTUnwrap(bridge.messages.first { $0.role == .user }?.content)
        XCTAssertTrue(message.contains("Git action: Push"))
        XCTAssertTrue(message.contains("Rejected https://example.test/repo"))
        XCTAssertFalse(message.contains("test-secret"))
        XCTAssertTrue(request.prompt.contains(message))
        XCTAssertFalse(request.prompt.contains("stage only the resolved files"))

        let (token, pending) = await state.permission.subscribe()
        let question = Task {
            try await state.handleAskUser(arguments: .object([
                "question": .string("Which branch should I keep?"),
                "options": .array([.string("Current"), .string("Incoming")]),
            ]), sessionKey: sessionID)
        }
        let queued = await pending.first { @Sendable request in request.toolName == "AskUserQuestion" }
        await state.permission.unsubscribe(token: token)
        let tool = try XCTUnwrap(queued)
        state.queuePermissionRequest(tool)
        XCTAssertEqual(window.presentedPermissionId, tool.id)
        let answer = try XCTUnwrap(window.submitQuestionAnswersHandler)
        answer(tool.id, [0: .single("Current")])
        let result = try await question.value
        XCTAssertEqual(result["content"]?.arrayValue?.first?["text"]?.stringValue, "User answered: Current")
        XCTAssertTrue(state.isStreaming(in: window))
        XCTAssertEqual(bridge.messages.reversed().lazy.compactMap { $0.toolCalls.last }.first?.id, "status")
        finish.continuation.finish()
        await state.sessionStates[sessionID]?.streamTask?.value
        XCTAssertEqual(state.threadStore.fetch(id: sessionID)?.isArchived, true)
    }

    private func showPullSheet(store: GitWorkflowStore, state: AppState, height: CGFloat) -> NSWindow {
        let host = NSHostingController(rootView: Color.clear
            .frame(width: 900, height: height)
            .sheet(item: Bindable(store).sheet) { _ in
                GitPullSheet(store: store).environment(state)
            })
        let window = NSWindow(contentViewController: host)
        window.center()
        window.orderBack(nil)
        var role: CFTypeRef?
        AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXRoleAttribute as CFString, &role)
        store.sheet = .pull
        return window
    }

    private func initializeDivergedBranches(_ repo: URL, fileCount: Int) async throws {
        try await initialize(repo, fileCount: fileCount)
        try await git("switch", "-c", "upstream", at: repo)
        try await commit("incoming", at: repo, fileCount: fileCount)
        try await git("switch", "main", at: repo)
        try await commit("local", at: repo, fileCount: fileCount)
        try await git("branch", "--set-upstream-to=upstream", at: repo)
    }

    private func initialize(_ repo: URL, fileCount: Int = 1) async throws {
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try await git("init", "-b", "main", at: repo)
        try await git("config", "user.name", "Git Test", at: repo)
        try await git("config", "user.email", "test@example.com", at: repo)
        try await git("config", "commit.gpgsign", "false", at: repo)
        try await commit("base", at: repo, fileCount: fileCount)
    }

    private func commit(_ revision: String, at repo: URL, fileCount: Int = 1) async throws {
        for index in 0..<fileCount {
            try Data(revision.utf8).write(to: repo.appending(path: "conflicted-file-\(index).txt"))
        }
        try await git("add", ".", at: repo)
        try await git("commit", "-qm", revision, at: repo)
    }

    private func git(_ args: String..., at repo: URL) async throws {
        if let error = await GitHelper.runWithError(args, at: repo.path) { throw AppError.streamFailed(error) }
    }

    private func waitForButton(_ title: String, in parent: NSWindow) async throws -> AnyObject {
        let deadline = ContinuousClock.now + .seconds(5)
        repeat {
            if let control = button(title, in: parent.attachedSheet) { return control }
            try await Task.sleep(for: .milliseconds(30))
        } while ContinuousClock.now < deadline
        return try XCTUnwrap(button(title, in: parent.attachedSheet), title)
    }

    private func button(_ title: String, in window: NSWindow?) -> AnyObject? {
        guard let window else { return nil }
        var elements: [AnyObject] = [window]
        while let element = elements.popLast() {
            let role = element.accessibilityRole?()
            if role == .button || role == .radioButton,
               element.accessibilityLabel?() == title || element.accessibilityTitle?() == title {
                return element
            }
            if let children = element.accessibilityChildren?() {
                elements.append(contentsOf: children.map { $0 as AnyObject })
            }
        }
        return nil
    }

    private func scrollView(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        return view.subviews.lazy.compactMap { self.scrollView(in: $0) }.first
    }
}
