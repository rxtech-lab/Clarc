import RxCodeCore
import RxCodeSync
import XCTest
@testable import RxCode

@MainActor
final class ManualHookClock: AgentHookClock {
    private(set) var now: Duration = .zero
    private var timers: [UUID: (deadline: Duration, action: @MainActor () -> Void)] = [:]
    var pendingTimers: Int { timers.count }

    func schedule(at deadline: Duration, _ action: @escaping @MainActor () -> Void) -> @MainActor () -> Void {
        let id = UUID()
        timers[id] = (deadline, action)
        return { [weak self] in self?.timers[id] = nil }
    }

    func advance(by duration: Duration) {
        let end = now + duration
        while let next = timers.filter({ $0.value.deadline <= end }).min(by: { $0.value.deadline < $1.value.deadline }) {
            now = max(now, next.value.deadline)
            timers[next.key] = nil
            next.value.action()
        }
        now = end
    }
}

/// Agents choosing IDE events, and how those events and job reports reach them.
@MainActor
final class AgentHookTests: XCTestCase {
    private var state: AppState!
    private var clock: ManualHookClock!
    private var backend: MockAgentBackend!
    private var folder: URL!
    private var project: Project!
    private let taskHook = AgentHookDefinition.taskCompleted.name
    private let jobHook = AgentHookDefinition.jobFinished.name

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        project = Project(name: "Shop", path: folder.appendingPathComponent("shop").path)
        try FileManager.default.createDirectory(atPath: project.path, withIntermediateDirectories: true)
        clock = ManualHookClock()
        backend = MockAgentBackend(provider: .claudeCode)
        state = makeState()
    }

    override func tearDown() async throws {
        await state.flushAgentHub()
        try? FileManager.default.removeItem(at: folder)
        state = nil
    }

    private func makeState(threadStore: ThreadStore = .inMemory()) -> AppState {
        let state = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        state.threadStore = threadStore
        state.agentHubStoreInstance = AgentHubStore(rootURL: folder)
        state.agentHubLoaded = true
        state.agentHookCenter = AgentHookCenter(clock: clock)
        state.registerBuiltInAgentHooks()
        state.agentBackendOverrides[.claudeCode] = backend
        state.projects = [project]
        return state
    }

    // MARK: Helpers

    /// An agent with a conversation whose turn is running, so messages queue.
    private func addAgent(_ name: String, hooks: [String] = [], busy: Bool = true) throws -> (id: UUID, session: String) {
        let agent = AgentProfile(name: name, agent: TaskAgentConfig(provider: .claudeCode, model: "opus"))
        state.agentProfiles.append(agent)
        let session = addConversation(to: agent.id, busy: busy)
        for hook in hooks { try state.subscribeAgent(agent.id, to: hook) }
        return (agent.id, session)
    }

    @discardableResult
    private func addConversation(to agentID: UUID, busy: Bool = true) -> String {
        let session = UUID().uuidString
        let summary = ChatSession.Summary(
            id: session, projectId: agentID, title: "Chat", createdAt: .now, updatedAt: .now, isPinned: false, agentProvider: .claudeCode
        )
        state.allSessionSummaries.append(summary)
        state.threadStore.upsert(summary)
        state.updateState(session) {
            $0.agentProvider = .claudeCode
            $0.messages = [ChatMessage(role: .user, content: "Hi")]
            $0.isStreaming = busy
            $0.activeStreamId = busy ? UUID() : nil
        }
        return session
    }

    private func addJob(_ agentID: UUID, session: String?, title: String = "Build") -> UUID {
        let job = AgentJob(agentId: agentID, kind: .shell, title: title, prompt: "make", status: .running, parentSessionId: session)
        state.agentJobs.append(job)
        return job.id
    }

    private func addTask(_ title: String, status: TaskStatus = .pending) -> ProjectTask {
        let task = ProjectTask(projectId: project.id, title: title, status: status)
        state.taskBoards[project.id, default: TaskBoard()].tasks.append(task)
        return task
    }

    private func move(_ task: ProjectTask, to status: TaskStatus) {
        state.updateBoard(project.id) { board in
            let index = board.tasks.firstIndex { $0.id == task.id }!
            board.tasks[index].status = status
        }
    }

    private func queued(_ session: String) -> [String] {
        state.threadStore.loadQueue(sessionKey: session).map(\.text)
    }

    private func waitUntil(_ what: String, _ condition: () async -> Bool) async throws {
        for _ in 0 ..< 500 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out: \(what)")
    }

    /// Lets deliveries that were started finish.
    private func settle() async throws { try await Task.sleep(for: .milliseconds(150)) }

    private func registration(_ name: String) throws -> UUID {
        try XCTUnwrap(state.agentHookCenter.registrationID(named: name))
    }

    private func count(_ needle: String, in texts: [String]) -> Int {
        texts.reduce(0) { $0 + $1.components(separatedBy: needle).count - 1 }
    }

    func testWorkflowOutcomesAndMergeAreDeliveredOnceToFollowers() throws {
        let hooks: [AgentHookDefinition] = [.ciCompleted, .ciPassed, .ciFailed, .branchMerged]
        let agent = try addAgent("Watcher", hooks: hooks.map(\.name))
        var observed: [String] = []
        state.agentHookCenter.onOccurrence = { event, _ in observed.append(event.hook.name) }
        let savedNotifications = state.notificationsEnabled
        defer { state.notificationsEnabled = savedNotifications }
        state.notificationsEnabled = false

        func snapshot(_ conclusion: String?, merged: Bool = false) -> ProjectCIStatus {
            let workflow = CIWorkflowStatus(workflowName: "Tests", workflowId: 1,
                status: conclusion == nil ? "in_progress" : "completed", conclusion: conclusion,
                htmlUrl: "https://github.com/shop/app/actions/runs/1", runNumber: 1, updatedAt: conclusion)
            return ProjectCIStatus(owner: "shop", repo: "app", branch: "feature", found: true,
                overallState: conclusion == "success" ? .success : .pending, lastUpdated: nil, headSha: "abc",
                prNumber: 8, prState: merged ? "merged" : "open", prUrl: nil, workflows: [workflow], failing: [])
        }
        let pending = snapshot(nil), failed = snapshot("failure"), passed = snapshot("success", merged: true)
        state.publishBranchEvents(for: project, previous: nil, status: passed)
        XCTAssertTrue(observed.isEmpty)
        state.publishBranchEvents(for: project, previous: pending, status: failed)
        state.publishBranchEvents(for: project, previous: failed, status: passed)
        state.publishBranchEvents(for: project, previous: failed, status: passed)
        let cancelled = snapshot("cancelled", merged: true)
        state.publishBranchEvents(for: project, previous: passed, status: cancelled)
        state.publishBranchEvents(for: project, previous: cancelled, status: cancelled)
        XCTAssertEqual(observed, ["ci.completed", "ci.failed", "branch.merged", "ci.completed", "ci.passed", "ci.completed"])
        let events = state.agentHookCenter.waitingEvents(for: agent.id)
        XCTAssertEqual(events.map { $0.hook.name }, observed)
        XCTAssertTrue(events.allSatisfy { $0.projectID == project.id && $0.fields["branch"] == "feature" })
    }

    func testThreadCompletionSharesOneOccurrenceWithThePetAndAgent() async throws {
        let agent = try addAgent("Watcher", hooks: [AgentHookDefinition.threadCompleted.name])
        var replies: [String] = []
        state.agentHookCenter.onOccurrence = { _, completion in
            if let completion { replies.append(completion.lastAssistantText) }
        }
        let hook = ThreadLifecycleEventHook(app: state)
        let payload = SessionEndPayload(project: project, sessionKey: "worker", sessionId: "worker",
            reason: .completed, turnDidError: false, lastAssistantText: "Done", deliveryID: "turn")
        for _ in 0..<2 { _ = await hook.afterSessionEnd(payload, controller: state.hookController) }
        XCTAssertEqual(replies, ["Done"])
        XCTAssertEqual(state.agentHookCenter.waitingEvents(for: agent.id).map(\.threadID), ["worker"])
    }

    func testThreadCompletionReportsTheWorkspaceThreadAcrossProviderChanges() async throws {
        let watcher = try addAgent("Watcher", hooks: [AgentHookDefinition.threadCompleted.name])
        let threadID = addConversation(to: project.id)
        let hook = ThreadLifecycleEventHook(app: state)
        func end(_ reason: SessionEndReason, failed: Bool = false, queued: Bool = false) async {
            let payload = SessionEndPayload(project: project, sessionKey: threadID, sessionId: "provider-session",
                reason: reason, turnDidError: failed, lastAssistantText: "", hasQueuedFollowups: queued,
                deliveryID: UUID().uuidString)
            _ = await hook.afterSessionEnd(payload, controller: state.hookController)
        }

        await end(.cancelled)
        await end(.completed, queued: true)
        XCTAssertTrue(state.agentHookCenter.waitingEvents(for: watcher.id).isEmpty)
        await end(.completed)
        await end(.completed, failed: true)
        let events = state.agentHookCenter.waitingEvents(for: watcher.id)
        XCTAssertEqual(events.map { $0.fields["outcome"] }, ["passed", "failed"])
        XCTAssertTrue(events.allSatisfy { $0.threadID == threadID && $0.fields["thread_id"] == threadID
            && $0.fields["title"] == "Chat" && $0.projectID == project.id })
    }

    // MARK: Catalog

    func testRegistrationIsIdempotentRejectsConflictsAndIssuesAFreshIDAfterWithdrawal() throws {
        let hook = AgentHookDefinition(name: "deploy.finished", title: "Deploy", description: "A deploy ended.", fields: [])
        let id = try state.registerAgentHook(hook)
        XCTAssertEqual(try state.registerAgentHook(hook), id)
        let changed = AgentHookDefinition(name: hook.name, title: "Deploy", description: "Something else.", fields: [])
        XCTAssertThrowsError(try state.registerAgentHook(changed)) {
            XCTAssertEqual($0 as? AgentHookError, .conflictingDefinition(hook.name))
        }
        let agent = try addAgent("A", hooks: [hook.name])
        XCTAssertEqual(state.publishAgentHook(id, occurrenceID: "1", fields: [:]), [agent.id])
        XCTAssertEqual(state.publishAgentHook(id, occurrenceID: "1", fields: [:]), [], "A repeated report is ignored")
        state.unregisterAgentHook(id)
        XCTAssertEqual(state.publishAgentHook(id, occurrenceID: "2", fields: [:]), [])
        XCTAssertNotEqual(try state.registerAgentHook(hook), id)
        XCTAssertFalse(state.isAgent(agent.id, subscribedTo: hook.name))
        XCTAssertEqual(clock.pendingTimers, 0)
    }

    func testToolsListSubscribeAndUnsubscribeForTheCallingAgentOnly() async throws {
        let caller = try addAgent("Caller")
        let other = try addAgent("Other")
        func call(_ action: String, _ hook: String? = nil, session: String) async throws -> JSONValue {
            var arguments: [String: JSONValue] = ["action": .string(action)]
            if let hook { arguments["hook"] = .string(hook) }
            let result = try await state.ideHandleToolCall(
                name: IDEToolRegistry.agentHooksTool.name, arguments: .object(arguments), sessionKey: session
            )
            return try JSONDecoder().decode(JSONValue.self, from: Data(XCTUnwrap(result["content"]?[0]?["text"]?.stringValue).utf8))
        }
        let listed = try await call("list", session: caller.session)
        XCTAssertEqual(listed.arrayValue?.compactMap { $0["hook"]?.stringValue }, AgentHookDefinition.builtIn.map(\.name))
        XCTAssertTrue(listed.arrayValue?.allSatisfy { $0["subscribed"]?.boolValue == false } == true)

        for _ in 0 ..< 2 {
            let result = try await call("subscribe", taskHook, session: caller.session)
            XCTAssertEqual(result["subscribed"]?.boolValue, true)
        }
        XCTAssertEqual(state.agentProfile(id: caller.id)?.hookSubscriptions, [taskHook])
        XCTAssertEqual(state.agentProfile(id: other.id)?.hookSubscriptions, [])
        for _ in 0 ..< 2 {
            let result = try await call("unsubscribe", taskHook, session: caller.session)
            XCTAssertEqual(result["subscribed"]?.boolValue, false)
        }
        do {
            _ = try await call("subscribe", "nope", session: caller.session)
            XCTFail("Unknown hook accepted")
        } catch IDEToolError.invalidArguments { }
    }

    func testEventsScreenListsTheCatalogAndAPhoneCanSwitchAHook() async throws {
        XCTAssertEqual(state.agentHookCatalog.map(\.name), AgentHookDefinition.builtIn.map(\.name))
        XCTAssertTrue(state.agentHookCatalog.allSatisfy { !$0.summary.isEmpty })
        let agent = try addAgent("A")
        for enabled in [true, true, false] {
            let result = try await state.performPhoneAgentRequest(
                .init(operation: .setHookEnabled, agentID: agent.id, enabled: enabled, hookName: taskHook)
            )
            XCTAssertTrue(result.ok)
            XCTAssertEqual(state.isAgent(agent.id, subscribedTo: taskHook), enabled)
        }
        state.unregisterAgentHook(try registration(taskHook))
        XCTAssertFalse(state.agentHookCatalog.contains { $0.name == taskHook })
        do {
            _ = try await state.performPhoneAgentRequest(
                .init(operation: .setHookEnabled, agentID: agent.id, enabled: true, hookName: taskHook)
            )
            XCTFail("A withdrawn hook was switched on")
        } catch AgentHookError.unknownHook { }
    }

    // MARK: Choice and timing

    func testTaskAndJobHooksAreSeparateChoices() async throws {
        let boards = try addAgent("Boards", hooks: [taskHook])
        let jobs = try addAgent("Jobs", hooks: [jobHook])
        let task = addTask("Checkout")
        let boardsJob = addJob(boards.id, session: boards.session, title: "Own job")
        let jobsJob = addJob(jobs.id, session: jobs.session)

        move(task, to: .done)
        await state.finishAgentJob(boardsJob, status: .succeeded, summary: "ok", error: nil)
        await state.finishAgentJob(jobsJob, status: .succeeded, summary: "ok", error: nil)
        clock.advance(by: .seconds(1))
        try await waitUntil("both delivered") { self.queued(boards.session).count == 2 && self.queued(jobs.session).count == 1 }

        let board = queued(boards.session)
        XCTAssertTrue(board[0].hasPrefix("[Background job finished]"), "The unsubscribed owner keeps its ordinary report")
        XCTAssertTrue(board[1].contains(task.id.uuidString))
        XCTAssertTrue(queued(jobs.session)[0].contains(jobHook))
        XCTAssertEqual(count(jobsJob.uuidString, in: queued(jobs.session)), 1)
        XCTAssertFalse(queued(jobs.session)[0].contains(task.id.uuidString))
    }

    func testRapidCompletionsArriveOnceInOrderAndOnlyGenuineTransitionsCount() async throws {
        let agent = try addAgent("A", hooks: [taskHook])
        let tasks = ["One", "Two", "Three"].map { addTask($0) }
        for task in tasks {
            move(task, to: .done)
            clock.advance(by: .milliseconds(300))
        }
        clock.advance(by: .seconds(1))
        try await waitUntil("batch") { self.queued(agent.session).count == 1 }
        let text = queued(agent.session)[0]
        let positions = try tasks.map { try XCTUnwrap(text.range(of: $0.id.uuidString)).lowerBound }
        XCTAssertEqual(positions, positions.sorted())

        // Saving or syncing the same state, or adding a finished item, is silent.
        move(tasks[0], to: .done)
        state.setTaskBoard(state.taskBoard(for: project.id), for: project.id, fromCloud: true)
        state.updateBoard(project.id) { $0.tasks.append(ProjectTask(projectId: self.project.id, title: "Imported", status: .done)) }
        XCTAssertEqual(clock.pendingTimers, 0)

        move(tasks[0], to: .pending)
        move(tasks[0], to: .done)
        clock.advance(by: .seconds(1))
        try await waitUntil("second batch") { self.queued(agent.session).count == 2 }
        XCTAssertTrue(queued(agent.session)[1].contains(tasks[0].id.uuidString))
        XCTAssertFalse(queued(agent.session)[1].contains(tasks[1].id.uuidString))
    }

    func testContinuousActivityIsReadyByFiveSeconds() throws {
        let center = AgentHookCenter(clock: clock)
        var batches: [(at: Duration, count: Int)] = []
        center.onBatchReady = { [clock] in batches.append((clock!.now, $1.count)) }
        let id = try center.register(.taskCompleted)
        let agent = UUID()
        for index in 0 ..< 12 {
            center.enqueue(AgentHookEvent(occurrenceID: "\(index)", registrationID: id, hook: .taskCompleted, occurredAt: .now), for: agent)
            clock.advance(by: .milliseconds(500))
        }
        XCTAssertEqual(batches.first?.at, .seconds(5))
        XCTAssertEqual(batches.first?.count, 10)
        clock.advance(by: .seconds(1))
        XCTAssertEqual(batches.reduce(0) { $0 + $1.count }, 12)
    }

    // MARK: Threads

    func testThreadCreationAndInterruptionAreReportedOnceToAgentsWithAccess() async throws {
        let hooks = [AgentHookDefinition.threadCreated.name, AgentHookDefinition.threadStopped.name]
        let agent = try addAgent("A", hooks: hooks)
        let native = UUID().uuidString
        await backend.enqueueScript([.systemInit(sessionId: native), .assistantText("Hi"), .result(sessionId: native)], forCwd: project.path)
        let created = try await state.sendCrossProject(
            projectId: project.id, threadId: nil, prompt: "Start", agentProvider: .claudeCode, timeoutSeconds: 5, includeIDEMCP: false
        )
        XCTAssertEqual(created.threadId, native)
        XCTAssertEqual(state.agentHookCenter.waitingEvents(for: agent.id).map(\.hook.name), [hooks[0]])

        // A later message, then a stop of the running turn.
        await backend.enqueueScript([.systemInit(sessionId: native), .assistantText("Working"), .result(sessionId: native, delay: 30)], forCwd: project.path)
        _ = try await state.sendCrossProject(projectId: nil, threadId: native, prompt: "More", waitForResponse: false, includeIDEMCP: false)
        XCTAssertEqual(state.sessionStates[native]?.isStreaming, true)
        await state.stopAgentThread(native)
        await state.stopAgentThread(native)
        XCTAssertEqual(state.agentHookCenter.waitingEvents(for: agent.id).map(\.hook.name), hooks)

        clock.advance(by: .seconds(1))
        try await waitUntil("delivered") { self.queued(agent.session).count == 1 }
        XCTAssertEqual(count("thread_id: \(native)", in: queued(agent.session)), 2, "Both events carry the thread's real id")
    }

    func testPhoneThreadsCountOnceAndHiddenOrInaccessibleThreadsAreSilent() async throws {
        let created = AgentHookDefinition.threadCreated.name
        let agent = try addAgent("A", hooks: [created, AgentHookDefinition.threadStopped.name])
        let request = UUID()
        let placeholder = state.createMobilePlaceholderSession(project: project, requestID: request)
        _ = state.createMobilePlaceholderSession(project: project, requestID: request)
        XCTAssertEqual(state.agentHookCenter.waitingEvents(for: agent.id).map(\.threadID), [placeholder])

        // A thread that opts out of hooks, and one in another agent's project.
        _ = try await state.sendCrossProject(
            projectId: project.id, threadId: nil, prompt: "Review", agentProvider: .claudeCode, timeoutSeconds: 5, skipHooks: true, includeIDEMCP: false
        )
        let other = try addAgent("B")
        let subagents = try XCTUnwrap(state.agentProfile(id: other.id)?.subagentProjectId)
        for id in [other.id, agent.id, subagents] {
            state.publishThreadCreated(ChatSession.Summary(
                id: UUID().uuidString, projectId: id, title: "", createdAt: .now, updatedAt: .now, isPinned: false
            ))
        }
        // Stopping the conversation events are delivered to must not wake it again.
        await state.stopAgentThread(agent.session)
        XCTAssertEqual(state.agentHookCenter.waitingEvents(for: agent.id).count, 1)
    }

    func testDeliveryCreatesOneConversationWithoutTriggeringItself() async throws {
        let profile = AgentProfile(name: "New", agent: TaskAgentConfig(provider: .claudeCode, model: "opus"))
        state.agentProfiles = [profile]
        try state.subscribeAgent(profile.id, to: taskHook)
        try state.subscribeAgent(profile.id, to: AgentHookDefinition.threadCreated.name)
        move(addTask("Checkout"), to: .done)
        clock.advance(by: .seconds(1))
        try await waitUntil("sent") { await self.backend.receivedRequests.count == 1 }
        try await settle()
        XCTAssertEqual(state.agentConversationSummaries(profile).count, 1)
        XCTAssertEqual(clock.pendingTimers, 0)
        let requests = await backend.receivedRequests
        XCTAssertEqual(requests.count, 1)
    }

    // MARK: Withdrawal

    func testWithdrawnJobHookFallsBackToTheOrdinaryReportAndKeepsTheOtherDeadline() async throws {
        for status in [AgentJob.Status.succeeded, .failed, .cancelled] {
            let agent = try addAgent("A \(status)", hooks: [taskHook, jobHook])
            let task = addTask("Checkout \(status)")
            let first = addJob(agent.id, session: agent.session)
            move(task, to: .done)
            clock.advance(by: .milliseconds(400))
            if status == .cancelled {
                await state.cancelAgentJob(first)
            } else {
                await state.finishAgentJob(first, status: status, summary: "done", error: nil)
            }
            XCTAssertEqual(state.agentJob(id: first)?.parentNotified, false)

            let id = try registration(jobHook)
            state.unregisterAgentHook(id)
            XCTAssertNotEqual(try state.registerAgentHook(.jobFinished), id)
            XCTAssertFalse(state.isAgent(agent.id, subscribedTo: jobHook))
            XCTAssertEqual(clock.pendingTimers, 1, "The board completion keeps its timer")
            try await waitUntil("settled") { self.state.agentJob(id: first)?.parentNotified == true }
            XCTAssertEqual(count(first.uuidString, in: queued(agent.session)), status == .cancelled ? 0 : 1)

            clock.advance(by: .milliseconds(500))
            try state.subscribeAgent(agent.id, to: jobHook)
            let second = addJob(agent.id, session: agent.session)
            await state.finishAgentJob(second, status: .succeeded, summary: "done", error: nil)
            clock.advance(by: .seconds(1))
            let expected = status == .cancelled ? 1 : 2
            try await waitUntil("batch") { self.queued(agent.session).count == expected }
            let batch = try XCTUnwrap(queued(agent.session).last)
            XCTAssertTrue(batch.contains(task.id.uuidString))
            XCTAssertTrue(batch.contains(second.uuidString))
            XCTAssertFalse(batch.contains(first.uuidString))
            // The next pass counts only its own agent's timer.
            state.unsubscribeAgent(agent.id, from: taskHook)
        }
    }

    func testRemovingOneEventKeepsTheOriginalDeadline() throws {
        let center = AgentHookCenter(clock: clock)
        var readyAt: Duration?
        center.onBatchReady = { [clock] _, _ in readyAt = clock!.now }
        let tasks = try center.register(.taskCompleted)
        let jobs = try center.register(.jobFinished)
        let agent = UUID()
        func add(_ id: UUID, _ hook: AgentHookDefinition) {
            center.enqueue(AgentHookEvent(occurrenceID: UUID().uuidString, registrationID: id, hook: hook, occurredAt: .now), for: agent)
        }
        add(jobs, .jobFinished)
        clock.advance(by: .milliseconds(400))
        add(tasks, .taskCompleted)
        clock.advance(by: .milliseconds(400))
        XCTAssertEqual(center.removeEvents(of: jobs).count, 1)
        clock.advance(by: .seconds(2))
        XCTAssertEqual(readyAt, .milliseconds(1400))

        // The limit still counts from the batch's first event, even once removed.
        let start = clock.now
        add(jobs, .jobFinished)
        clock.advance(by: .milliseconds(500))
        add(tasks, .taskCompleted)
        _ = center.removeEvents(of: jobs)
        for _ in 0 ..< 10 {
            clock.advance(by: .milliseconds(500))
            add(tasks, .taskCompleted)
            if readyAt! > start { break }
        }
        XCTAssertEqual(readyAt, start + .seconds(5))
    }

    func testUnsubscribingBetweenReadinessAndHandoffStillStopsDelivery() async throws {
        let agent = try addAgent("A", hooks: [taskHook, jobHook])
        let job = addJob(agent.id, session: agent.session)
        move(addTask("Checkout"), to: .done)
        await state.finishAgentJob(job, status: .succeeded, summary: "ok", error: nil)
        clock.advance(by: .seconds(1))
        // The batch is ready, but its delivery hasn't had a chance to run.
        state.unsubscribeAgent(agent.id, from: taskHook)
        state.unsubscribeAgent(agent.id, from: jobHook)
        try state.subscribeAgent(agent.id, to: taskHook)
        try await waitUntil("ordinary report") { self.queued(agent.session).count == 1 }
        try await settle()
        XCTAssertEqual(queued(agent.session).count, 1)
        XCTAssertTrue(queued(agent.session)[0].hasPrefix("[Background job finished]"))
    }

    // MARK: Competing outcomes

    func testTheFirstRecordedOutcomeIsTheOnlyOneDelivered() async throws {
        for cancelFirst in [false, true] {
            let agent = try addAgent("A", hooks: [jobHook])
            let job = addJob(agent.id, session: agent.session)
            if cancelFirst {
                // The child thread is still stopping when its success arrives.
                let child = addConversation(to: try XCTUnwrap(state.agentProfile(id: agent.id)).subagentProjectId)
                let index = try XCTUnwrap(state.agentJobs.firstIndex { $0.id == job })
                state.agentJobs[index].sessionKey = child
                var cancelReturned = false
                let cancellation = Task { await state.cancelAgentJob(job); cancelReturned = true }
                while state.agentJob(id: job)?.status == .running { await Task.yield() }
                XCTAssertFalse(cancelReturned)
                await state.finishAgentJob(job, status: .succeeded, summary: "late", error: nil, exitCode: 0)
                await cancellation.value
                XCTAssertEqual(state.sessionStates[child]?.isStreaming, false)
            } else {
                await state.finishAgentJob(job, status: .succeeded, summary: "ok", error: nil, exitCode: 0)
                await state.cancelAgentJob(job)
            }
            clock.advance(by: .seconds(1))
            try await waitUntil("delivered") { self.queued(agent.session).count == 1 }
            let winner: AgentJob.Status = cancelFirst ? .cancelled : .succeeded
            XCTAssertEqual(state.agentJob(id: job)?.status, winner)
            XCTAssertEqual(state.agentJob(id: job)?.exitCode, cancelFirst ? nil : 0)
            XCTAssertTrue(queued(agent.session)[0].contains("Status: \(winner.rawValue)"))
            XCTAssertEqual(state.sessionStates[agent.session]?.isStreaming, true, "The parent turn keeps running")

            // Release the turn and drain the queue.
            let home = state.agentWorkingDirectory(state.agentProfile(id: agent.id)!)
            let before = await backend.receivedRequests.count
            await backend.enqueueScript([.systemInit(sessionId: agent.session), .result(sessionId: agent.session)], forCwd: home)
            state.updateState(agent.session) { $0.isStreaming = false; $0.activeStreamId = nil }
            await state.flushNextQueuedMessageIfNeeded(sessionID: agent.session)
            try await waitUntil("drained") { await self.backend.receivedRequests.count > before }
            try await settle()
            let prompts = await backend.receivedRequests.dropFirst(before).map(\.prompt)
            XCTAssertEqual(prompts.filter { $0.contains("job_id: \(job.uuidString)") }.count, 1)
            XCTAssertFalse(state.stateForSession(agent.session).messages.contains { $0.role == .user && $0.content.contains(job.uuidString) })
            XCTAssertEqual(queued(agent.session), [])
        }
    }

    func testUnsubscribedOwnersKeepReportsAndSilentCancellation() async throws {
        let agent = try addAgent("A")
        let (ok, bad, stopped) = (addJob(agent.id, session: agent.session), addJob(agent.id, session: agent.session), addJob(agent.id, session: agent.session))
        await state.finishAgentJob(ok, status: .succeeded, summary: nil, error: nil)
        await state.finishAgentJob(bad, status: .failed, summary: nil, error: "boom")
        await state.cancelAgentJob(stopped)
        XCTAssertEqual(queued(agent.session).count, 2)
        XCTAssertTrue(state.agentJobs.allSatisfy(\.parentNotified))
    }

    func testAnOrdinaryReportAlreadyQueuedSatisfiesTheBatchedJob() async throws {
        let agent = try addAgent("A", hooks: [taskHook, jobHook])
        let job = addJob(agent.id, session: agent.session)
        let task = addTask("Checkout")
        move(task, to: .done)
        await state.finishAgentJob(job, status: .succeeded, summary: "ok", error: nil)
        let report = try XCTUnwrap(state.agentJob(id: job)).completionReport
        state.threadStore.appendQueued(sessionKey: agent.session, message: QueuedMessage(text: report, attachments: [], reportedJobIDs: [job]))
        clock.advance(by: .seconds(1))
        try await waitUntil("batch") { self.queued(agent.session).count == 2 }
        XCTAssertEqual(count(job.uuidString, in: queued(agent.session)), 1)
        XCTAssertEqual(count(task.id.uuidString, in: queued(agent.session)), 1)
        XCTAssertEqual(state.agentJob(id: job)?.parentNotified, true)
    }

    func testJobsFromTwoConversationsReportToTheirOwnParents() async throws {
        let agent = try addAgent("A", hooks: [jobHook, taskHook])
        let newer = addConversation(to: agent.id)
        let first = addJob(agent.id, session: agent.session)
        let second = addJob(agent.id, session: newer)
        await state.finishAgentJob(first, status: .succeeded, summary: nil, error: nil)
        await state.finishAgentJob(second, status: .failed, summary: nil, error: "boom")
        clock.advance(by: .seconds(1))
        try await waitUntil("both") { self.queued(agent.session).count == 1 && self.queued(newer).count == 1 }
        XCTAssertTrue(queued(agent.session)[0].contains(first.uuidString))
        XCTAssertFalse(queued(agent.session)[0].contains(second.uuidString))
        XCTAssertTrue(queued(newer)[0].contains(second.uuidString))
    }

    func testIdleConversationReceivesTheBatchAsATurn() async throws {
        let agent = try addAgent("A", hooks: [jobHook], busy: false)
        let job = addJob(agent.id, session: agent.session)
        await state.finishAgentJob(job, status: .failed, summary: nil, error: "boom")
        XCTAssertEqual(state.agentJob(id: job)?.parentNotified, false)
        clock.advance(by: .seconds(1))
        try await waitUntil("sent") { await self.backend.receivedRequests.count == 1 }
        let prompt = await backend.receivedRequests[0].prompt
        XCTAssertTrue(prompt.contains(job.uuidString))
        XCTAssertTrue(prompt.contains(AgentPromptBuilder.noReply))
        XCTAssertEqual(state.stateForSession(agent.session).messages.filter { $0.role == .user }.map(\.content), ["Hi"])
        XCTAssertEqual(state.agentJob(id: job)?.parentNotified, true)
    }

    // MARK: Lifecycle

    func testChoicesSurviveEditsAndRestartAndWithdrawalStaysWithdrawn() async throws {
        let first = try addAgent("First", hooks: [taskHook, jobHook])
        let second = try addAgent("Second", hooks: [taskHook, jobHook])
        state.unsubscribeAgent(first.id, from: taskHook)
        for id in [first.id, second.id] {
            var edited = try XCTUnwrap(state.agentProfile(id: id))
            edited.name += " edited"
            edited.hookSubscriptions = []
            state.upsertAgent(edited)
        }
        await state.flushAgentHub()
        state = makeState()
        await state.loadAgentHubFromDisk()
        XCTAssertEqual(state.agentProfile(id: first.id)?.hookSubscriptions, [jobHook])
        XCTAssertEqual(state.agentProfile(id: second.id)?.hookSubscriptions, [taskHook, jobHook])

        state.unregisterAgentHook(try registration(jobHook))
        // The removal is written without the usual delay.
        await state.agentHubPersistenceTask?.value
        state = makeState()
        await state.loadAgentHubFromDisk()
        XCTAssertEqual(state.agentProfile(id: first.id)?.hookSubscriptions, [])
        XCTAssertEqual(state.agentProfile(id: second.id)?.hookSubscriptions, [taskHook])

        // A hook withdrawn before profiles load is removed from them too.
        state = makeState()
        state.agentHubLoaded = false
        state.unregisterAgentHook(try registration(taskHook))
        try state.registerAgentHook(.taskCompleted)
        await state.loadAgentHubFromDisk()
        XCTAssertEqual(state.agentProfile(id: second.id)?.hookSubscriptions, [])
    }

    func testDeletingAnAgentDiscardsItsWaitingBatch() async throws {
        let agent = try addAgent("A", hooks: [taskHook, jobHook])
        move(addTask("Checkout"), to: .done)
        let finished = addJob(agent.id, session: agent.session)
        _ = addJob(agent.id, session: agent.session, title: "Still running")
        await state.finishAgentJob(finished, status: .succeeded, summary: nil, error: nil)
        XCTAssertEqual(clock.pendingTimers, 1)
        await state.deleteAgent(id: agent.id)
        XCTAssertEqual(clock.pendingTimers, 0)
        clock.advance(by: .seconds(6))
        try await settle()
        XCTAssertEqual(queued(agent.session), [])
        let requests = await backend.receivedRequests
        XCTAssertTrue(requests.isEmpty)
    }

    func testQuittingWithAPendingReportDeliversItOnceAfterRestart() async throws {
        for alreadyQueued in [false, true] {
            let store = ThreadStore.inMemory()
            state = makeState(threadStore: store)
            let agent = try addAgent("A", hooks: [jobHook])
            let job = addJob(agent.id, session: agent.session)
            await state.finishAgentJob(job, status: .succeeded, summary: "ok", error: nil)
            let cancelled = addJob(agent.id, session: agent.session)
            await state.cancelAgentJob(cancelled)
            if alreadyQueued {
                let report = try XCTUnwrap(state.agentJob(id: job)).completionReport
                store.appendQueued(sessionKey: agent.session, message: QueuedMessage(text: report, attachments: [], reportedJobIDs: [job]))
            }
            // Quit inside the quiet period: the outcome was saved at once.
            await state.agentHubPersistenceTask?.value

            let before = await backend.receivedRequests.count
            let summaries = state.allSessionSummaries
            state = makeState(threadStore: store)
            state.allSessionSummaries = summaries
            await state.loadAgentHubFromDisk()
            try await waitUntil("report after restart") { await self.backend.receivedRequests.count > before }
            try await settle()
            let prompts = await backend.receivedRequests.dropFirst(before).map(\.prompt)
            XCTAssertEqual(prompts.count, 1)
            XCTAssertEqual(prompts.filter { $0.contains("job_id: \(job.uuidString)") }.count, 1)
            XCTAssertEqual(state.agentJob(id: job)?.parentNotified, true)
            XCTAssertEqual(queued(agent.session), [])
            await state.flushAgentHub()
        }
    }
}

extension AgentHookTests {
    func testNewHelperUsesWorkerToolsAndReportsToTheOriginatingConversation() async throws {
        let owner = try addAgent("Nova")
        let worker = UUID().uuidString
        await backend.enqueueScript([.systemInit(sessionId: worker), .assistantText("Sidebar fixed."), .result(sessionId: worker)], forCwd: project.path)
        let job = try state.assignWork(agentId: owner.id, request: .init(title: "Fix sidebar", prompt: "Fix width", projectID: project.id),
                                       parentSessionId: owner.session)
        try await waitUntil("one final report") { self.queued(owner.session).count == 1 }
        let finished = try XCTUnwrap(state.agentJob(id: job.id))
        XCTAssertEqual(finished.status, .succeeded)
        XCTAssertEqual(finished.sessionKey, worker)
        XCTAssertEqual(finished.resultSummary, "Sidebar fixed.")
        XCTAssertEqual(finished.reports.count, 1)
        XCTAssertTrue(queued(owner.session)[0].contains("Sidebar fixed."))
        let requests = await backend.receivedRequests
        XCTAssertEqual(requests.map(\.toolPolicy.role), [.helper])
        XCTAssertEqual(state.agentToolRole(forSession: owner.session), .mainAgent)
        XCTAssertThrowsError(try state.checkToolRole(IDEToolRegistry.agentRunBackgroundTaskTool.name, sessionKey: owner.session))
        XCTAssertEqual(state.agentToolRole(forSession: worker), .direct)
    }

    func testWaitingAssignmentAndOverdueChecksStayWithTheirWorker() async throws {
        let owner = try addAgent("Nova")
        let worker = addConversation(to: project.id)
        let originalTurn = state.stateForSession(worker).activeStreamId
        let job = try state.assignWork(agentId: owner.id, request: .init(title: "Fix sidebar", prompt: "Fix width", threadID: worker),
                                       parentSessionId: owner.session)
        try await waitUntil("assignment queued in busy thread") { self.queued(worker) == ["Fix width"] }
        let time = Date.now.addingTimeInterval(-60)
        let first = try state.scheduleCheck(jobID: job.id, at: time, reason: "Build", prompt: "Check result")
        let second = try state.scheduleCheck(jobID: job.id, at: time.addingTimeInterval(1), reason: "Tests", prompt: "Check result")
        for _ in 0..<2 { state.deliverDueChecks([second, first], jobID: job.id) }
        try await waitUntil("coalesced check") { self.queued(worker).count == 2 }
        XCTAssertEqual(state.agentJob(id: job.id)?.deliveries.filter { $0.kind == .check }.map(\.id), [first.id])
        XCTAssertTrue(queued(worker)[1].contains("Tests"))
        XCTAssertEqual(state.assignmentPresentation(try XCTUnwrap(state.agentJob(id: job.id))).phase, .waiting)
        await state.cancelAgentJob(job.id)
        XCTAssertTrue(queued(worker).isEmpty)
        XCTAssertNil(state.nextCheck(forAssignment: job.id))
        XCTAssertEqual(state.stateForSession(worker).activeStreamId, originalTurn)
    }

    func testRestartLeavesUnconfirmedCheckForUserDecision() async throws {
        let owner = try addAgent("Nova")
        let worker = addConversation(to: project.id, busy: false)
        var job = AgentJob(agentId: owner.id, kind: .subagent, title: "Check build", prompt: "Check build",
                           status: .running, sessionKey: worker, parentSessionId: owner.session)
        var check = AgentJob.Delivery(kind: .check, text: "Check result")
        check.state = .sending
        job.record(check)
        state.recordAgentJob(job)
        await state.flushAgentHub()
        let saved = await state.agentHubStore.load()
        state.agentJobs = saved.jobs
        await state.recoverAssignments()
        await state.recoverAssignments()
        XCTAssertEqual(state.agentJob(id: job.id)?.unconfirmedDelivery?.id, check.id)
        let requests = await backend.receivedRequests
        XCTAssertTrue(requests.isEmpty)
        XCTAssertTrue(queued(worker).isEmpty)
    }

    func testApprovalFallbackAndLateContactProduceOneMessage() async throws {
        let owner = try addAgent("Nova")
        let worker = addConversation(to: project.id)
        let turn = try XCTUnwrap(state.stateForSession(worker).activeStreamId)
        var job = AgentJob(agentId: owner.id, kind: .subagent, title: "Fix sidebar", prompt: "Fix width",
                           status: .running, sessionKey: worker, parentSessionId: owner.session)
        job.record(.init(id: turn, kind: .assignment, text: job.prompt))
        state.recordAgentJob(job)
        state.agentIntakeClock = clock
        XCTAssertTrue(state.assignmentNeedsUser(promptID: "permission", sessionKey: worker, title: "Edit", isQuestion: false))
        XCTAssertEqual(state.assignmentPresentation(try XCTUnwrap(state.agentJob(id: job.id))).phase, .needsApproval)
        clock.advance(by: .seconds(59))
        XCTAssertTrue(state.agentProfile(id: owner.id)!.phoneMessages.isEmpty)
        clock.advance(by: .seconds(1))
        XCTAssertEqual(state.agentProfile(id: owner.id)?.phoneMessages.count, 1)
        XCTAssertNotNil(state.claimAgentContact(sessionKey: owner.session, approvalID: "permission"))
        XCTAssertNotNil(state.agentJob(id: job.id)?.pendingApproval)
        try await waitUntil("approval routed to owner") { !self.queued(owner.session).isEmpty }
    }

    func testSubagentPromptShowsInMainConversationAndReachesMainAgent() async throws {
        let owner = try addAgent("Nova")
        let subagents = try XCTUnwrap(state.agentProfile(id: owner.id)).subagentProjectId
        let helper = addConversation(to: subagents)
        state.queuePermissionRequest(PermissionRequest(
            id: "helper-edit", toolName: "Edit", toolInput: [:], runToken: "token", sessionId: helper
        ))
        let request = try XCTUnwrap(state.mobilePendingRequests["helper-edit"])
        XCTAssertEqual(request.relaySessionId, owner.session)
        XCTAssertTrue(request.isShown(inSession: owner.session))
        XCTAssertTrue(request.isShown(inSession: helper))
        XCTAssertTrue(request.isRelayed(toSession: owner.session))
        XCTAssertEqual(state.helperPromptSourceTitle(forSession: helper), "Chat")
        try await waitUntil("prompt relayed to owner") { !self.queued(owner.session).isEmpty }
        XCTAssertTrue(queued(owner.session)[0].contains("approval_id: helper-edit"))
        XCTAssertTrue(queued(owner.session)[0].contains("thread_id: \(helper)"))

        // Repeats of the same prompt are told once.
        state.queuePermissionRequest(request)
        try await settle()
        XCTAssertEqual(queued(owner.session).count, 1)

        // The main agent's own prompts already show in its conversation.
        state.queuePermissionRequest(PermissionRequest(
            id: "own-edit", toolName: "Edit", toolInput: [:], runToken: "token", sessionId: owner.session
        ))
        XCTAssertNil(state.mobilePendingRequests["own-edit"]?.relaySessionId)
    }

    func testCalendarOnlyCountsCurrentTimedEvents() {
        let now = Date.now
        let event = CalendarBusyEntry(start: now.addingTimeInterval(-60), end: now.addingTimeInterval(60))
        var ignored: [CalendarBusyEntry] = []
        for flag in [\CalendarBusyEntry.isAllDay, \.isMarkedFree, \.isCanceled, \.isDeclined] {
            var entry = event
            entry[keyPath: flag] = true
            ignored.append(entry)
        }
        XCTAssertEqual(CalendarBusyEntry.availability(of: ignored, at: now), .free)
        let next = CalendarBusyEntry(start: event.end, end: event.end.addingTimeInterval(60))
        XCTAssertEqual(CalendarBusyEntry.availability(of: [next, event], at: now), .busy(until: next.end))
    }
}
