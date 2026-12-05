#if DEBUG
import RxCodeCore
import RxCodeSync
import XCTest
@testable import RxCode

@MainActor
final class ReminderRecordingTests: XCTestCase {
    private let fixture = ReminderRecording.self

    private func runner() throws -> URL {
        try XCTUnwrap(Bundle.main.url(forResource: "ReminderReleaseTests", withExtension: "txt"))
    }

    private func keepEvidence(_ journal: ReminderRecordingTake.Journal, name: String) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let attachment = XCTAttachment(data: try encoder.encode(journal), uniformTypeIdentifier: "public.json")
        attachment.name = name + ".json"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testMonitorDispatchesOneWorkerEditAndPersistsMobileOrder() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let take = ReminderRecordingTake(root: root)
        let app = AppState(startBackgroundServices: false)
        app.installReminderRecording(take)
        _ = try await take.prepare(reset: true, control: false, runner: runner())
        try await app.seedReminderRecording(take)
        try await take.finishReset()
        app.projects = await app.persistence.loadProjects()
        app.allSessionSummaries = app.threadStore.loadAllSummaries()
        await app.loadAgentHubFromDisk()
        await app.loadAllTaskBoards()
        let project = try XCTUnwrap(app.projects.first { $0.id == fixture.project })
        let board = app.taskBoard(for: project.id)
        XCTAssertEqual(board.tasks(in: .pending).map(\.id), [fixture.releaseCard, fixture.repairCard, fixture.helpCard])
        XCTAssertEqual(board.tasks(in: .pending).map(\.agent.provider), [.codex, .claudeCode, .localAgent])
        XCTAssertEqual(board.savedViews.first?.sort(for: .pending).field, .manual)
        XCTAssertEqual(app.mobileThreadSummaries().first { $0.sessionId == fixture.repairThread }?.title, fixture.title)
        let skill = try await app.marketplace.skillContent(named: "reminder-testing", for: .codex)
        XCTAssertEqual(skill, fixture.skill)
        let tools = try await app.mcp.list(projectPath: project.path)
        XCTAssertTrue(tools.contains { $0.name == "release-tests" })

        // Reorder while the repair card is still pending and the worker has not claimed it.
        let move = TaskBoardRequestPayload(projectID: project.id, operation: .moveTask, taskID: fixture.repairCard,
                                           status: .pending, sortIndex: 0)
        await app.handleMobileTaskBoardRequest(move, fromHex: "rehearsal")
        let deadline = ContinuousClock.now + .seconds(5)
        var saved = await app.persistence.loadTaskBoard(projectId: project.id)
        while saved.tasks(in: .pending).first?.id != fixture.repairCard, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
            saved = await app.persistence.loadTaskBoard(projectId: project.id)
        }
        XCTAssertEqual(saved.tasks(in: .pending).map(\.id), [fixture.repairCard, fixture.releaseCard, fixture.helpCard])
        let mobile = await app.mobileTaskBoardSnapshot(for: project.id)
        XCTAssertEqual(mobile.board.tasks(in: .pending).first?.id, fixture.repairCard)

        let result = try await app.sendCrossProject(projectId: fixture.monitor, threadId: fixture.monitorThread,
                                                    prompt: fixture.watch, timeoutSeconds: 15)
        XCTAssertNil(result.error)
        XCTAssertTrue(result.assistantText.contains("received 2"))
        let waiting = await take.snapshot()
        XCTAssertEqual(waiting.phase, .awaitingDecision)
        let initialAlerts = try await take.alerts()
        XCTAssertEqual(initialAlerts.count, 2)
        let approval = try await app.sendCrossProject(projectId: fixture.monitor, threadId: fixture.monitorThread,
                                                      prompt: "Yes. Fix it and rerun the test.", timeoutSeconds: 15)
        XCTAssertNil(approval.error)
        let job = app.sessionStates[fixture.repairThread]?.streamTask
        await job?.value
        let repeated = try await app.sendCrossProject(projectId: fixture.project, threadId: fixture.repairThread,
                                                       prompt: fixture.instruction, timeoutSeconds: 15)
        XCTAssertNil(repeated.error)
        let journal = await take.snapshot()
        XCTAssertEqual(journal.events.filter { $0.action == "edit" }.map(\.thread), [fixture.repairThread])
        XCTAssertEqual(journal.events.filter { $0.action == "rerun" }.count, 1)
        XCTAssertEqual(journal.events.filter { $0.action == "test" }.count, 2)
        XCTAssertEqual(journal.phase, .passed)
        let passedAlerts = try await take.alerts()
        XCTAssertEqual(passedAlerts.count, 1)
        let worker = try XCTUnwrap(app.allSessionSummaries.first { $0.id == fixture.repairThread })
        let transcript = await app.persistence.loadFullSession(summary: worker, cwd: project.path)
        XCTAssertTrue(transcript?.messages.contains { $0.role == .user && $0.content == fixture.instruction } == true)
        XCTAssertTrue(transcript?.messages.contains { $0.role == .assistant && $0.content.contains("testReminderFiresOnce passed") } == true)
        XCTAssertTrue(app.mobileBranchBriefings().contains { $0.briefing.contains("received 1") })

        try keepEvidence(journal, name: "approved-monitor-to-worker")
    }

    func testPassingControlDeclineSilenceAndReset() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString).appending(path: "Reminder Release")
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        let take = ReminderRecordingTake(root: root)
        let runner = try runner()
        for scenario in ["control", "declined", "unanswered", "written"] {
            _ = try await take.prepare(reset: true, control: scenario == "control", runner: runner)
            try await take.finishReset()
            let check = try await take.reply(thread: fixture.monitorThread, prompt: fixture.watch)
            XCTAssertEqual(check.effect, scenario == "control" ? .none : .contact)
            if scenario == "declined" {
                _ = try await take.reply(thread: fixture.monitorThread, prompt: "No. Do not fix it.")
                _ = try await take.reply(thread: fixture.repairThread, prompt: fixture.instruction)
            } else if scenario == "written" {
                _ = try await take.reply(thread: fixture.repairThread, prompt: fixture.instruction)
            } else {
                _ = try await take.reply(thread: fixture.monitorThread, prompt: "Did you say fix it and rerun the test?")
            }
            let next = try await take.reply(thread: fixture.monitorThread, prompt: "Check again")
            XCTAssertEqual(next.effect, .none)
            let count = try await take.alerts().count
            XCTAssertEqual(count, ["control", "written"].contains(scenario) ? 1 : 2)
            let journal = await take.snapshot()
            XCTAssertEqual(journal.events.filter { $0.action == "edit" }.count, scenario == "written" ? 1 : 0)
            let reopened = ReminderRecordingTake(root: root)
            let seeded = try await reopened.prepare(reset: false, control: false, runner: runner)
            XCTAssertFalse(seeded)
            let resumed = await reopened.snapshot()
            XCTAssertEqual(resumed.take, journal.take)
            XCTAssertEqual(resumed.phase, journal.phase)
            try keepEvidence(journal, name: scenario)
        }
    }
}
#endif
