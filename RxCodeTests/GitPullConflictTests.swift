import AppKit
import RxCodeCore
import SwiftUI
import ViewInspector
import XCTest
@testable import RxCode

@MainActor
final class GitPullConflictTests: XCTestCase {
    func testLongConflictScrollsInsideThePullSheetAndKeepsItsActionsReachable() async throws {
        let repo = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: repo) }
        try await initialize(repo, fileCount: 80)
        try await git("switch", "-c", "upstream", at: repo)
        try await commit("incoming", at: repo, fileCount: 80)
        try await git("switch", "main", at: repo)
        try await commit("local", at: repo, fileCount: 80)
        try await git("branch", "--set-upstream-to=upstream", at: repo)

        let store = GitWorkflowStore(root: repo.path)
        await store.reload()
        var fixCount = 0
        let host = NSHostingController(rootView: Color.clear
            .frame(width: 900, height: 560)
            .sheet(item: Bindable(store).sheet) { _ in
                GitPullSheet(store: store) { fixCount += 1 }
            })
        let window = NSWindow(contentViewController: host)
        window.center()
        window.orderBack(nil)
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            window.orderOut(nil)
        }
        var role: CFTypeRef?
        AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXRoleAttribute as CFString, &role)
        store.sheet = .pull
        let pull = String(localized: "Pull")
        let ok = String(localized: "OK")
        let fix = String(localized: "Fix with Agent")
        func press(_ title: String) async throws {
            let button = try await waitForButton(title, in: window)
            XCTAssertEqual(button.accessibilityPerformPress?(), true, title)
        }
        try await press(pull)
        _ = try await waitForButton(ok, in: window)
        XCTAssertFalse(store.snapshot.hasUnmergedFiles)
        XCTAssertNil(button(fix, in: window.attachedSheet))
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
        XCTAssertEqual(fixCount, 1)
        try await press(ok)

        let banner = GitPendingOperationBanner(store: store) { fixCount += 1 }
        try banner.inspect().find(button: fix).tap()
        XCTAssertEqual(fixCount, 2)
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
        let thread = try await store.startConflictResolution(for: project, using: state)
        await state.sessionStates[thread]?.streamTask?.value
        XCTAssertEqual(thread, sessionID)
        let requests = await backend.receivedRequests
        XCTAssertEqual(requests.map(\.cwd), [linked.path])
        XCTAssertTrue(requests.first?.prompt.contains("stage only the resolved files") == true)
        let summary = try XCTUnwrap(state.allSessionSummaries.first { $0.id == thread })
        XCTAssertEqual(summary.projectId, project.id)
        XCTAssertEqual(summary.worktreePath, linked.path)

        try Data("resolved".utf8).write(to: linked.appending(path: "conflicted-file-0.txt"))
        try await git("add", "conflicted-file-0.txt", at: linked)
        do {
            _ = try await store.startConflictResolution(for: project, using: state)
            XCTFail("A resolved index started another agent.")
        } catch AppError.streamFailed {
            let count = await backend.receivedRequests.count
            XCTAssertEqual(count, 1)
        }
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
