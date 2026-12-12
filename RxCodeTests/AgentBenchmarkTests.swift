import XCTest
import RxCodeCore
@testable import RxCode

extension CodingPlanTests {
    private var benchmarkTeam: [BenchmarkParticipant] {
        [planner, host].map { BenchmarkParticipant(model: $0, providerName: $0.provider.displayNameText) }
    }

    func testBenchmarkKeepsWorktreeAndExcludesChatHistory() async throws {
        let session = ChatSession(id: UUID().uuidString, projectId: project.id, title: "Earlier chat",
                                  messages: [ChatMessage(role: .user, content: "Previous request")],
                                  agentProvider: .acp, model: reviewer.id, origin: .legacyRxCode,
                                  worktreePath: repo.path, worktreeBranch: "comparison")
        state.allSessionSummaries = [session.summary]
        await persistence.stubFullSession(session)
        window.currentSessionId = session.id
        window.inputText = "New request"
        let source = try await state.chatCreationSource(.init(.benchmark, sessionID: session.id, goal: window.inputText), in: window)
        XCTAssertTrue(source.transcript.isEmpty)
        XCTAssertEqual(source.worktreePath, repo.path)
        XCTAssertEqual(source.worktreeBranch, "comparison")
        XCTAssertEqual(window.inputText, "New request")
    }

    func testBenchmarkRequiresPromptAndDistinctParticipants() {
        let team = benchmarkTeam
        XCTAssertNil(AgentBenchmark(prompt: " \n", team: team))
        XCTAssertNil(AgentBenchmark(prompt: "Compare", team: [team[0]]))
        XCTAssertNil(AgentBenchmark(prompt: "Compare", team: [team[0], team[0]]))
        var saved = team[0]
        saved.profile = AgentProfile(name: "Editor", instructions: "Use plain English.")
        XCTAssertNotNil(AgentBenchmark(prompt: "Compare", team: [team[0], saved]))
        XCTAssertTrue(saved.request(for: "Compare").contains("Use plain English."))
        XCTAssertTrue(saved.request(for: "Compare").hasSuffix("Compare"))
    }

    private func initializeBenchmarkRepo() async throws {
        _ = try await GitHelper.readOutput(["init", "-b", "main"], at: repo.path)
        _ = try await GitHelper.readOutput(["-c", "user.name=Test", "-c", "user.email=test@example.com",
                                            "-c", "commit.gpgsign=false", "commit", "--allow-empty", "-m", "Base"], at: repo.path)
    }

    func testBenchmarkRejectsNonRepoBeforeDispatch() async throws {
        let run = try XCTUnwrap(AgentBenchmark(prompt: "Compare", team: benchmarkTeam))
        do {
            try await state.startBenchmark(run, project: project, sourcePath: nil, in: window)
            XCTFail("Expected a Git checkout error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Git"))
        }
        XCTAssertTrue(state.allSessionSummaries.isEmpty)
    }

    func testBenchmarkRollsBackUnusedCheckoutOnBranchCollision() async throws {
        try await initializeBenchmarkRepo()
        let run = try XCTUnwrap(AgentBenchmark(prompt: "Compare", team: benchmarkTeam))
        let prefix = "benchmark/\(run.id.uuidString.lowercased().prefix(12))"
        _ = try await GitHelper.readOutput(["branch", "\(prefix)/agent-2"], at: repo.path)
        do {
            _ = try await run.prepare(at: repo.path)
            XCTFail("Expected the existing branch to prevent setup")
        } catch {
            let worktrees = try await GitWorktreeService.shared.listWorktrees(baseRepo: repo)
            XCTAssertEqual(worktrees.count, 1)
            let branches = await GitHelper.listLocalBranches(at: repo.path)
            XCTAssertFalse(branches.contains("\(prefix)/agent-1"))
            XCTAssertTrue(branches.contains("\(prefix)/agent-2"))
        }
    }

    func testBenchmarkHistoryGroupsByRunAndRetainsSelection() async throws {
        let run = UUID()
        let start = Date()
        let title = "Same prompt"
        let first = ChatSession(id: "one", projectId: project.id, title: title, messages: [],
                                createdAt: start, updatedAt: start, benchmarkID: run)
        let second = ChatSession(id: "two", projectId: project.id, title: title, messages: [],
                                 createdAt: start.addingTimeInterval(1), updatedAt: start.addingTimeInterval(5), benchmarkID: run)
        let other = ChatSession(id: "other", projectId: project.id, title: title, messages: [],
                                createdAt: start, updatedAt: start.addingTimeInterval(2), benchmarkID: UUID())
        let ordinary = ChatSession(id: "normal", projectId: project.id, title: title, messages: [],
                                   createdAt: start, updatedAt: start, threadLabel: "Benchmark · Not grouped")
        state.allSessionSummaries = [second, other, first, ordinary].map(\.summary)
        for item in state.allSessionSummaries { state.threadStore.upsert(item) }
        for scope in [project.id, nil] {
            let rows = HistoryListView.filteredSummaries(from: state.allSessionSummaries, projectId: scope, showArchived: false)
            XCTAssertEqual(rows.map(\.id), ["one", "other", "normal"])
            XCTAssertEqual(rows.first?.updatedAt, second.updatedAt)
        }
        XCTAssertEqual(state.historyRowID(for: "two"), "one")
        XCTAssertEqual(state.historyRowID(for: "normal"), "normal")
        let cutoff = start.addingTimeInterval(0.5)
        XCTAssertEqual(state.threadStore.archiveStale(olderThan: cutoff), ["normal"])
        XCTAssertFalse(state.threadStore.fetch(id: first.id)?.isArchived ?? true)
        await state.archiveSession(first, in: window)
        XCTAssertEqual(Set(state.allSessionSummaries.filter(\.isArchived).map(\.id)), ["one", "two"])
        await state.unarchiveSession(first)
        XCTAssertTrue(state.allSessionSummaries.allSatisfy { !$0.isArchived })
        await state.deleteSession(first, in: window)
        XCTAssertEqual(state.allSessionSummaries.map(\.id), ["other", "normal"])
    }

    func testBenchmarkRunsInIndependentPersistentChats() async throws {
        try await initializeBenchmarkRepo()
        let head = await GitHelper.headCommit(at: repo.path)
        let base = try XCTUnwrap(head)
        let first = backend(.codex)
        let second = backend(.claudeCode)
        let run = try XCTUnwrap(AgentBenchmark(prompt: "Compare this approach", team: benchmarkTeam))
        let root = AppSupport.bundleScopedURL.appendingPathComponent("worktrees/benchmark/\(run.id.uuidString.lowercased())")
        defer { try? FileManager.default.removeItem(at: root) }
        let folderA = root.appendingPathComponent("agent-1")
        let folderB = root.appendingPathComponent("agent-2")
        try "Original".write(to: repo.appendingPathComponent("output.txt"), atomically: true, encoding: .utf8)
        await first.enqueueScript([.systemInit(sessionId: "benchmark-a"), .assistantText("First answer", delay: 0.7),
                                   .result(sessionId: "benchmark-a")], forCwd: folderA.path)
        await second.enqueueScript([.systemInit(sessionId: "benchmark-b"), .assistantText("Second answer"),
                                    .result(sessionId: "benchmark-b")], forCwd: folderB.path)
        window.isInitialized = true
        state.registerLiveWindow(window)
        let ids = try await state.startBenchmark(run, project: project, sourcePath: nil, in: window)
        XCTAssertEqual(ids.count, 2)
        let tasks = ids.compactMap { state.sessionStates[state.resolveCurrentSessionId($0)]?.streamTask }
        for task in tasks { await task.value }
        let requests = await first.receivedRequests + second.receivedRequests
        XCTAssertEqual(requests.map(\.cwd), [folderA.path, folderB.path])
        XCTAssertTrue(requests.allSatisfy { $0.prompt.contains(run.prompt) && $0.sessionId == nil && !$0.isEphemeral })
        let store = ThreadStore(container: state.threadStore.container)
        let chats = store.benchmarkThreads(run.id)
        XCTAssertEqual(chats.map(\.id), ["benchmark-a", "benchmark-b"])
        XCTAssertEqual(chats.map(\.worktreePath), [folderA.path, folderB.path])
        XCTAssertEqual(Set(chats.compactMap(\.worktreeBranch)).count, 2)
        XCTAssertEqual(window.currentSessionId, "benchmark-a")
        XCTAssertEqual(chats.groupingBenchmarks().map(\.id), ["benchmark-a"])
        XCTAssertEqual(state.allSessionSummaries.groupingBenchmarks().map(\.id), ["benchmark-a"])
        XCTAssertEqual(state.historyRowID(for: "benchmark-b"), "benchmark-a")
        for chat in chats {
            XCTAssertEqual(store.fetch(id: chat.id)?.benchmarkBaseCommit, base)
            XCTAssertTrue(chat.threadLabel?.contains("Benchmark") == true)
            let path = try XCTUnwrap(chat.worktreePath)
            let tip = await GitHelper.headCommit(at: path)
            XCTAssertEqual(tip, base)
            let output = URL(fileURLWithPath: path).appendingPathComponent("output.txt")
            XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
            try chat.id.write(to: output, atomically: true, encoding: .utf8)
            let summary = try await AgentBenchmark.changeSummary(at: path, from: base)
            XCTAssertTrue(summary.contains("output.txt"))
        }
        let saves = await persistence.savedSessions()
        XCTAssertTrue(saves.contains { $0.session.messages.contains { $0.content.contains("First answer") } })
        XCTAssertTrue(saves.contains { $0.session.messages.contains { $0.content.contains("Second answer") } })
        XCTAssertEqual(try String(contentsOf: repo.appendingPathComponent("output.txt"), encoding: .utf8), "Original")
        XCTAssertEqual(try String(contentsOf: folderA.appendingPathComponent("output.txt"), encoding: .utf8), "benchmark-a")
    }
}
