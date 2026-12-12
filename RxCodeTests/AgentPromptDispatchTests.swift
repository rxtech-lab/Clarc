import RxCodeCore
import RxCodeSync
import XCTest
@testable import RxCode

@MainActor
final class AgentPromptDispatchTests: XCTestCase {
    func testRelayPublisherSelectsOnlyTheCurrentPersonalAgentConversation() {
        let state = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let agent = AgentProfile(name: "Relay fixture")
        state.agentProfiles = [agent]
        state.agentHubLoaded = true
        state.sessionIdRedirect["pending-primary"] = "primary"
        state.allSessionSummaries = [
            ChatSession(id: "primary", projectId: agent.id).summary,
            ChatSession(id: "earlier", projectId: agent.id, updatedAt: .distantPast).summary,
            ChatSession(id: "archive", projectId: agent.id, isArchived: true).summary,
            ChatSession(id: "collaboration", projectId: agent.id, threadLabel: AgentJob.collaborationThreadLabel).summary,
            ChatSession(id: "helper", projectId: agent.subagentProjectId).summary,
            ChatSession(id: "project", projectId: UUID()).summary
        ]

        XCTAssertEqual(state.agentRelaySessionID(for: "primary"), "primary")
        XCTAssertEqual(state.agentRelaySessionID(for: "pending-primary"), "primary")
        for session in ["earlier", "archive", "collaboration", "helper", "project"] {
            XCTAssertNil(state.agentRelaySessionID(for: session), session)
        }
    }

    func testRelayDeliveryCoalescesOnlyUnsentAdjacentBubbleVersions() throws {
        let delivery = AgentRelayDelivery()
        let messageID = UUID()
        let first = relayBubble(id: messageID, content: "First", revision: 1)
        delivery.enqueue(first)
        let inFlight = try XCTUnwrap(delivery.takeNext())
        delivery.enqueue(relayBubble(id: messageID, content: "Second", revision: 2))
        let replacement = relayBubble(id: messageID, content: "Third", kind: .messageUpdated, revision: 3)
        delivery.enqueue(replacement)
        let nextMessage = relayBubble(id: UUID(), content: "Another bubble", revision: 4)
        delivery.enqueue(nextMessage)

        XCTAssertEqual(inFlight.id, first.id)
        XCTAssertEqual(inFlight.update.message?.content, "First")
        let next = try XCTUnwrap(delivery.takeNext())
        XCTAssertEqual(next.update.kind, .messageAppended)
        XCTAssertEqual(next.update.message?.content, "Third")
        XCTAssertEqual(next.update.agentRelayRevision, 3)
        XCTAssertEqual(delivery.takeNext()?.id, nextMessage.id)
        XCTAssertNil(delivery.takeNext())
    }

    func testRelayDeliveryReportsLostEventsAfterOverflow() throws {
        let delivery = AgentRelayDelivery()
        for revision in 1...AgentRelayDelivery.maximumPendingCount {
            delivery.enqueue(relayBubble(id: UUID(), content: "Queued", revision: UInt64(revision)))
        }
        let latest = relayBubble(id: UUID(), content: "Latest", revision: UInt64(AgentRelayDelivery.maximumPendingCount + 1))
        delivery.enqueue(latest)

        let gap = try XCTUnwrap(delivery.takeNext())
        XCTAssertTrue(gap.requiresSnapshot)
        XCTAssertEqual(gap.update.kind, .statusChanged)
        XCTAssertEqual(gap.update.agentRelayRevision, latest.update.agentRelayRevision.map { $0 - 1 })
        XCTAssertEqual(delivery.takeNext()?.id, latest.id)
        XCTAssertNil(delivery.takeNext())
    }

    private func relayBubble(
        id: UUID, content: String, kind: SessionUpdatePayload.Kind = .messageAppended, revision: UInt64
    ) -> AgentRelayDelivery.Event {
        .init(update: .init(sessionID: "agent", kind: kind, message: ChatMessage(id: id, role: .assistant, content: content),
                            agentRelayRevision: revision))
    }

    func testReadRepliesStaySuppressedAfterLeavingChatWithoutSuppressingNewText() {
        let state = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let controller = AppStateHookController(app: state)
        let sessionID = UUID().uuidString
        let message = ChatMessage(role: .assistant, content: "First reply")
        let receipt = AssistantReplyReceipt(messageID: message.id, text: message.content)
        state.updateState(sessionID) { $0.messages = [message] }

        XCTAssertTrue(controller.shouldNotifyAssistantReply(sessionId: sessionID, receipt: receipt))
        let viewID = UUID()
        state.setViewedChat(sessionID, for: viewID)
        state.setViewedChat(nil, for: viewID)
        XCTAssertFalse(controller.shouldNotifyAssistantReply(sessionId: sessionID, receipt: receipt))

        let followUp = AssistantReplyReceipt(messageID: message.id, text: "First reply with more text")
        XCTAssertTrue(controller.shouldNotifyAssistantReply(sessionId: sessionID, receipt: followUp))
        NotificationService.shared.markAssistantRepliesRead([followUp])
        XCTAssertFalse(controller.shouldNotifyAssistantReply(sessionId: sessionID, receipt: followUp))
    }

    func testAgentBubblesAreQueuedBeforeTheTurnEndsAndOnlyOnce() throws {
        let state = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let agent = AgentProfile(name: "Scout")
        let sessionID = UUID().uuidString
        let streamID = UUID()
        let startedAt = Date.now
        state.workspaceDefaults = WorkspaceDefaults(workspaceID: sessionID)
        let previousRouting = NotificationService.shared.routing
        defer {
            NotificationService.shared.routing = previousRouting
            UserDefaults.standard.removeObject(forKey: state.workspaceDefaults.key(NotificationRouting.defaultsKey))
        }
        state.agentProfiles = [agent]
        state.registerAgentSession(sessionID, projectId: agent.id)
        state.notificationRouting[.agentResponseComplete] = .pairedDevices
        state.updateState(sessionID) {
            $0.activeStreamId = streamID
            $0.streamingStartDate = startedAt
            $0.isStreaming = true
        }

        state.applyTextDelta("Private notes\n\nMore private notes", for: sessionID)
        state.flushPendingUpdates(for: sessionID)
        XCTAssertTrue(state.stateForSession(sessionID).handledAgentBubbles.isEmpty)

        var expectedBubbles: [UUID: Int] = [:]
        for text in ["First bubble", "Second bubble"] {
            let toolID = UUID().uuidString
            state.beginToolCall(id: toolID, name: AgentMessagingTool.Kind.text.rawValue, for: sessionID)
            state.applyToolCallInput(id: toolID, input: ["text": .string(text)], for: sessionID)
            let messageID = try XCTUnwrap(state.stateForSession(sessionID).messages.last?.id)
            XCTAssertEqual(state.stateForSession(sessionID).handledAgentBubbles, expectedBubbles)

            state.updateState(sessionID) { $0.pendingToolResults.append((toolID, "Sent.", false)) }
            state.flushPendingUpdates(for: sessionID)
            expectedBubbles[messageID, default: 0] += 1
            XCTAssertEqual(state.stateForSession(sessionID).handledAgentBubbles, expectedBubbles)
            XCTAssertTrue(state.stateForSession(sessionID).isStreaming)
        }

        state.finalizeStreamSession(for: sessionID)
        let viewID = UUID()
        state.setViewedChat(sessionID, for: viewID)
        XCTAssertTrue(state.isViewingChat(sessionID))
        state.notifyCompletedAgentBubbles(sessionID: sessionID, startedAt: startedAt, completedStreamID: streamID)
        XCTAssertEqual(state.stateForSession(sessionID).handledAgentBubbles, expectedBubbles)

        state.setViewedChat(nil, for: viewID)
        XCTAssertFalse(state.isViewingChat(sessionID))
        state.notifyCompletedAgentBubbles(sessionID: sessionID, startedAt: startedAt, completedStreamID: streamID)
        XCTAssertEqual(state.stateForSession(sessionID).handledAgentBubbles, expectedBubbles)
    }

    func testClearMessagesScopesDeletionAndProtectsNewMessagesFromRetries() async throws {
        let persistence = MockAppStatePersistence()
        let state = AppState(persistence: persistence, startBackgroundServices: false)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        state.agentHubStoreInstance = AgentHubStore(rootURL: folder)
        state.agentHubLoaded = true
        var agent = AgentProfile(name: "Scout")
        agent.primarySessionId = "current"
        agent.phoneMessages = [.init(body: "Reminder", sessionID: "current")]
        let teammate = AgentProfile(name: "Calendar")
        state.agentProfiles = [agent, teammate]
        state.allSessionSummaries = [
            ChatSession(id: "current", projectId: agent.id).summary,
            ChatSession(id: "archive", projectId: agent.id, isArchived: true).summary,
            ChatSession(id: "collaboration", projectId: agent.id, threadLabel: AgentJob.collaborationThreadLabel).summary,
            ChatSession(id: "helper", projectId: agent.subagentProjectId).summary,
            ChatSession(id: "other", projectId: teammate.id).summary
        ]
        let request = AgentRequestPayload(operation: .clearMessages, agentID: agent.id)
        state.updateState("current") { $0.isStreaming = true }
        do {
            _ = try await state.performPhoneAgentRequest(request)
            XCTFail("An active reply must finish before clearing messages")
        } catch {
            XCTAssertEqual(state.allSessionSummaries.count, 5)
        }
        state.updateState("current") { $0.isStreaming = false }
        _ = try await state.performPhoneAgentRequest(request)
        XCTAssertEqual(state.allSessionSummaries.map(\.id), ["collaboration", "helper", "other"])
        let records = await persistence.deletedSessionRecords()
        XCTAssertEqual(Set(records.map { $0.sessionId }), ["current", "archive"])
        let saved = await state.agentHubStore.load().agents.first
        XCTAssertEqual(saved?.lastMessageClearID, request.clientRequestID)
        XCTAssertNil(saved?.primarySessionId)
        XCTAssertEqual(saved?.phoneMessages.count, 0)
        state.allSessionSummaries.append(ChatSession(id: "fresh", projectId: agent.id).summary)
        _ = try await state.performPhoneAgentRequest(request)
        XCTAssertEqual(state.agentConversationSummary(agent)?.id, "fresh")
    }

    func testEmailUsesAssignedMailboxAndConfirmsOtherRecipients() async throws {
        let state = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let agent = AgentProfile(id: AgentMailboxFixture.agentID, name: "Mail")
        state.agentProfiles = [agent]
        state.registerAgentSession("main", projectId: agent.id)
        state.registerAgentSession("helper", projectId: agent.subagentProjectId)
        let tool = IDEToolRegistry.agentSendEmailTool.name
        let message: JSONValue = .object(["subject": .string("Recap"), "text": .string("Hello")])
        XCTAssertTrue(state.agentHubTools(forSession: "main").contains { $0.name == tool })
        XCTAssertFalse(state.agentHubTools(forSession: "helper").contains { $0.name == tool })
        do {
            _ = try await state.ideHandleToolCall(name: tool, arguments: message, sessionKey: "helper")
            XCTFail("Helper sent mail directly")
        } catch IDEToolError.notSupported { }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AgentMailboxFixture.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let api = CloudAgentClient(baseURL: URL(string: "https://mail.example")!, session: session) { _ in "fixture" }
        func send(_ arguments: JSONValue) async throws -> JSONValue {
            let result = try await state.sendAgentEmail(agentID: agent.id, arguments: arguments, sessionKey: "main",
                                                        api: api, accountEmail: "owner@example.com")
            let text = try XCTUnwrap(result["content"]?[0]?["text"]?.stringValue)
            return try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
        }
        let sent = try await send(message)
        XCTAssertEqual(sent["status"]?.stringValue, "sent")
        XCTAssertEqual(sent["from"]?.stringValue, "mail@agents.example")
        XCTAssertEqual(sent["to"]?[0]?.stringValue, "owner@example.com")
        var fields = try XCTUnwrap(message.objectValue)
        fields["from"] = .string("someone@example.com")
        do {
            _ = try await send(.object(fields))
            XCTFail("Accepted a model-supplied sender")
        } catch IDEToolError.invalidArguments { }

        fields["from"] = nil
        fields["to"] = .string("other@example.com")
        let sending = Task { try await send(.object(fields)) }
        defer { sending.cancel() }
        for _ in 0..<100 where state.agentConfirmations(forSession: "main").isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        let confirmation = try XCTUnwrap(state.agentConfirmations(forSession: "main").first)
        XCTAssertTrue(confirmation.request.title.contains("other@example.com"))
        state.settleAgentConfirmation(id: confirmation.id, confirmed: false)
        let cancelled = try await sending.value
        XCTAssertEqual(cancelled["status"]?.stringValue, "cancelled")
    }

    func testAgentRenameUpdatesAndPersistsOnlyTheCallingAgent() async throws {
        let state = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = AgentHubStore(rootURL: folder)
        state.agentHubStoreInstance = store
        state.agentHubLoaded = true

        let session = "agent-rename-test"
        var agent = AgentProfile(name: "Calendar", instructions: "Check upcoming events.")
        agent.primarySessionId = session
        let teammate = AgentProfile(name: "Scout")
        state.agentProfiles = [agent, teammate]
        state.registerAgentSession(session, projectId: agent.id)

        let tool = IDEToolRegistry.agentRenameTool.name
        XCTAssertTrue(state.agentHubTools(forSession: session).contains { $0.name == tool })
        let result = try await state.ideHandleToolCall(
            name: tool, arguments: .object(["name": .string("  Agenda\n")]), sessionKey: session
        )
        let text = try XCTUnwrap(result["content"]?[0]?["text"]?.stringValue)
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: Data(text.utf8)), ["name": "Agenda"])

        let saved = try XCTUnwrap(state.agentProfile(id: agent.id))
        XCTAssertEqual(saved.name, "Agenda")
        XCTAssertEqual(saved.primarySessionId, session)
        XCTAssertEqual(saved.subagentProjectId, agent.subagentProjectId)
        XCTAssertEqual(saved.instructions, agent.instructions)
        XCTAssertEqual(state.agentProfile(id: teammate.id)?.name, teammate.name)
        let prompt = state.agentPromptContext(projectId: agent.id, sessionKey: session, provider: .codex, model: nil, hasIDETools: true)
        XCTAssertTrue(prompt.hasPrefix("# You are Agenda"))

        await state.agentHubPersistenceTask?.value
        let persisted = await store.load().agents
        XCTAssertEqual(persisted.map(\.id), [agent.id, teammate.id])
        XCTAssertEqual(persisted.map(\.name), ["Agenda", "Scout"])
    }

    func testAgentRenameRejectsUnownedSessionsAndInvalidArguments() async throws {
        let state = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let agent = AgentProfile(name: "Calendar")
        state.agentProfiles = [agent]
        state.registerAgentSession("conversation", projectId: agent.id)
        state.registerAgentSession("subagent", projectId: agent.subagentProjectId)
        let tool = IDEToolRegistry.agentRenameTool.name
        let arguments: JSONValue = .object(["name": .string("Agenda")])

        for session in ["subagent", "ordinary-thread"] {
            XCTAssertFalse(state.agentHubTools(forSession: session).contains { $0.name == tool })
            do {
                _ = try await state.ideHandleToolCall(name: tool, arguments: arguments, sessionKey: session)
                XCTFail("Unexpected rename from \(session)")
            } catch IDEToolError.notSupported { }
        }

        let invalid: [JSONValue] = [.object(["name": .string(" \n")]), .object([:]),
                                    .object(["name": .string("Agenda"), "agent_id": .string(UUID().uuidString)])]
        for arguments in invalid {
            do {
                _ = try await state.ideHandleToolCall(name: tool, arguments: arguments, sessionKey: "conversation")
                XCTFail("Unexpected rename with invalid arguments")
            } catch IDEToolError.invalidArguments { }
        }
        XCTAssertEqual(state.agentProfile(id: agent.id)?.name, agent.name)
    }

    func testStartupErrorReturnsWithoutWaitingForAnIDAndTheSameThreadCanRetry() async throws {
        let state = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let project = Project(name: "Recovering checkout", path: NSTemporaryDirectory())
        state.projects = [project]
        let backend = MockAgentBackend(provider: .codex)
        state.agentBackendOverrides[.codex] = backend
        let reason = "The project folder is unavailable."
        let failure = MockAgentBackend.Step(delay: 0, event: .user(UserMessage(toolUseId: nil, content: reason, isError: true)))
        await backend.enqueueScript([failure, .result(sessionId: "", isError: true)], forCwd: project.path)
        let start = ContinuousClock.now
        let failed = try await state.sendCrossProject(projectId: project.id, threadId: nil, prompt: "Check the project",
                                                      agentProvider: .codex, timeoutSeconds: 8, includeIDEMCP: false)
        XCTAssertLessThan(start.duration(to: .now), .seconds(4))
        XCTAssertEqual(failed.error, reason)
        XCTAssertTrue(failed.threadId.hasPrefix("pending-"))
        XCTAssertNil(state.resumeSessionId(for: .codex, threadId: failed.threadId))
        XCTAssertEqual(state.sessionStates[failed.threadId]?.isStreaming, false)

        let nativeID = UUID().uuidString
        await backend.enqueueScript([.systemInit(sessionId: nativeID), .assistantText("Ready"),
                                     .result(sessionId: nativeID)], forCwd: project.path)
        let retry = try await state.sendCrossProject(projectId: project.id, threadId: failed.threadId, prompt: "Retry",
                                                     agentProvider: .codex, timeoutSeconds: 5, includeIDEMCP: false)
        XCTAssertTrue(retry.done)
        XCTAssertEqual(retry.threadId, nativeID)
        let requests = await backend.receivedRequests
        XCTAssertEqual(requests.count, 2)
        XCTAssertNil(requests.last?.sessionId)
    }

    func testSlowGitLookupAllowsAgentToFinishAndRecordsTheBranchOnThePromotedThread() async throws {
        let state = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let project = Project(name: "Slow checkout", path: NSTemporaryDirectory())
        state.projects = [project]
        let backend = MockAgentBackend(provider: .claudeCode)
        state.agentBackendOverrides[.claudeCode] = backend
        let sessionID = UUID().uuidString
        await backend.enqueueScript([.systemInit(sessionId: sessionID), .assistantText("Finished"),
                                     .result(sessionId: sessionID)], forCwd: project.path)
        let (branches, release) = AsyncStream<String>.makeStream()
        defer { release.finish() }
        state.checkoutBranchLookup = { _ in
            for await branch in branches { return branch }
            return nil
        }
        let result = try await state.sendCrossProject(projectId: project.id, threadId: nil, prompt: "Check this folder",
                                                      agentProvider: .claudeCode, timeoutSeconds: 5, includeIDEMCP: false)
        let requests = await backend.receivedRequests
        XCTAssertEqual(requests.count, 1)
        XCTAssertTrue(result.done)
        XCTAssertNil(result.error)
        XCTAssertEqual(result.threadId, sessionID)
        XCTAssertNil(state.ciBranchesBySessionId[sessionID])
        release.yield("feature/slow-mount")
        let deadline = ContinuousClock.now + .seconds(3)
        while state.ciBranchesBySessionId[sessionID] == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(state.ciBranchesBySessionId[sessionID], ["feature/slow-mount"])
        XCTAssertEqual(state.threadStore.fetch(id: sessionID)?.checkoutBranch, "feature/slow-mount")
        if let pending = requests.first?.clientSessionKey, pending != sessionID {
            XCTAssertNil(state.ciBranchesBySessionId[pending])
        }
    }

    func testOlderCheckoutLookupCannotOverwriteTheNextTurn() async throws {
        let state = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let session = UUID().uuidString, project = UUID(), first = UUID(), next = UUID()
        let (branches, release) = AsyncStream<String>.makeStream()
        defer { release.finish() }
        state.checkoutBranchLookup = { _ in
            for await branch in branches { return branch }
            return nil
        }
        state.updateState(session) { $0.activeStreamId = first }
        let previousLookup = state.recordThreadCheckout(sessionId: session, projectId: project, cwd: "/first", streamId: first)
        state.checkoutBranchLookup = { _ in "new" }
        state.updateState(session) { $0.activeStreamId = next }
        let currentLookup = state.recordThreadCheckout(sessionId: session, projectId: project, cwd: "/next", streamId: next)
        await currentLookup?.value
        state.updateState(session) { $0.activeStreamId = nil }
        release.yield("old")
        release.finish()
        await previousLookup?.value
        XCTAssertEqual(state.ciBranchesBySessionId[session], ["new"])
    }

    func testDesktopAndPhoneDeliverFollowupsToTheRunningAgent() async throws {
        let state = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let clock = ManualHookClock()
        state.agentIntakeClock = clock
        state.agentIntakeNow = { Date(timeIntervalSince1970: 1000) }
        let backend = MockAgentBackend(provider: .claudeCode)
        state.agentBackendOverrides[.claudeCode] = backend
        await backend.setAcceptsSteering(true)
        var agent = AgentProfile(name: "Calendar")
        agent.workingDirectory = NSTemporaryDirectory()
        let session = UUID().uuidString
        agent.primarySessionId = session
        state.agentProfiles = [agent]
        state.allSessionSummaries = [.init(id: session, projectId: agent.id, title: agent.name,
                                           createdAt: .now, updatedAt: .now, isPinned: false, agentProvider: .claudeCode)]
        let stream = UUID()
        state.updateState(session) {
            $0.agentProvider = .claudeCode
            $0.isStreaming = true
            $0.activeStreamId = stream
            $0.messages = [.init(role: .assistant, content: "Checking", isStreaming: true)]
        }
        let window = WindowState()
        window.selectedProject = state.agentConversationProject(agent)
        window.currentSessionId = session
        window.generalRoute = .agents
        window.inputText = "Check Friday"
        await state.send(in: window)
        let phone = UserMessagePayload(sessionID: session, text: "And Saturday")
        await state.handleMobileUserMessage(phone, fromHex: "test-peer")
        await state.handleMobileUserMessage(phone, fromHex: "test-peer")
        let linked = try await state.sendMessageToAgent(agent.id, text: "Also Sunday")

        let beforeCutoff = await backend.steeredPrompts
        XCTAssertTrue(beforeCutoff.isEmpty)
        clock.advance(by: .milliseconds(360))
        for _ in 0..<100 where await backend.steeredPrompts.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        let delivered = await backend.steeredPrompts
        XCTAssertEqual(delivered.count, 1)
        XCTAssertTrue(delivered.first?.contains("Message 1:\nCheck Friday\n\nMessage 2:\nAnd Saturday\n\nMessage 3:\nAlso Sunday") == true)
        XCTAssertEqual(linked, session)
        XCTAssertEqual(state.sessionStates[session]?.activeStreamId, stream)
        XCTAssertEqual(state.sessionStates[session]?.messages.map(\.content), ["Checking", "Check Friday", "And Saturday", "Also Sunday"])
        XCTAssertEqual(state.sessionStates[session]?.messages.first?.isStreaming, false)
        XCTAssertTrue(state.threadStore.loadQueue(sessionKey: session).isEmpty)
    }

    func testAgentFollowupStartsOneTurnInTheSameChatWhenLiveInputIsDeclined() async throws {
        let state = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let clock = ManualHookClock()
        state.agentIntakeClock = clock
        state.agentIntakeNow = { Date(timeIntervalSince1970: 1000) }
        let backend = MockAgentBackend(provider: .claudeCode)
        state.agentBackendOverrides[.claudeCode] = backend
        var agent = AgentProfile(name: "Calendar")
        agent.agent = TaskAgentConfig(provider: .claudeCode, model: "sonnet")
        agent.workingDirectory = NSTemporaryDirectory()
        let session = UUID().uuidString
        state.agentProfiles = [agent]
        state.allSessionSummaries = [.init(id: session, projectId: agent.id, title: agent.name,
                                           createdAt: .now, updatedAt: .now, isPinned: false, agentProvider: .claudeCode)]
        state.updateState(session) {
            $0.model = "haiku"
            $0.permissionMode = .acceptEdits
            $0.agentProvider = .claudeCode
            $0.isStreaming = true
            $0.activeStreamId = UUID()
            $0.messages = [.init(role: .assistant, content: "Checking", isStreaming: true)]
        }

        let linked = try await state.sendMessageToAgent(agent.id, text: "Check next week", displayText: "Next week")
        clock.advance(by: .seconds(2))
        for _ in 0..<100 where await backend.declinedSteerCount == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        let current = try XCTUnwrap(state.sessionStates[linked]?.activeStreamId)
        let early = await backend.receivedRequests
        XCTAssertTrue(early.isEmpty)
        state.updateState(linked) { $0.activeStreamId = nil; $0.isStreaming = false }
        state.agentTurnEnded(current, sessionKey: linked)
        for _ in 0..<200 where await backend.receivedRequests.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        await state.sessionStates[linked]?.streamTask?.value

        let requests = await backend.receivedRequests
        let declined = await backend.declinedSteerCount
        XCTAssertEqual(declined, 1)
        XCTAssertEqual(linked, session)
        XCTAssertEqual(requests.map(\.sessionId), [session])
        XCTAssertEqual(requests.first?.model, "sonnet")
        XCTAssertEqual(requests.first?.permissionMode, .auto)
        XCTAssertTrue(requests.first?.prompt.hasSuffix("Check next week") == true)
        XCTAssertTrue(requests.first?.prompt.contains("[Tapback] Liked “Next week”") == true)
        XCTAssertEqual(state.sessionStates[session]?.messages.filter { $0.role == .user }.map(\.content), ["Next week"])
        XCTAssertTrue(state.threadStore.loadQueue(sessionKey: session).isEmpty)
    }

    func testClaudeTodoInstructionsFollowBridgeAvailability() async throws {
        let appState = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let project = Project(name: "Todos", path: NSTemporaryDirectory())
        appState.projects = [project]
        let backend = MockAgentBackend(provider: .claudeCode)
        appState.agentBackendOverrides[.claudeCode] = backend

        for includeIDE in [true, false] {
            _ = try await appState.sendCrossProject(
                projectId: project.id,
                threadId: nil,
                prompt: "Track the work.",
                agentProvider: .claudeCode,
                waitForResponse: true,
                timeoutSeconds: 10,
                includeIDEMCP: includeIDE
            )
            let requests = await backend.receivedRequests
            let request = try XCTUnwrap(requests.last)
            let context = try XCTUnwrap(request.extraSystemPrompt)
            XCTAssertEqual(request.ideBridgeCommand != nil, includeIDE)
            XCTAssertEqual(context.contains("`mcp__rxcode-ide__ide__set_todos`"), includeIDE)
            XCTAssertEqual(context.contains("`TodoWrite`"), !includeIDE)
        }
    }

    func testConfiguredPromptsReachClaudeAndCodex() async throws {
        let previousGlobalPrompt = UserDefaults.standard.object(forKey: "globalAgentPrompt")
        defer {
            if let previousGlobalPrompt {
                UserDefaults.standard.set(previousGlobalPrompt, forKey: "globalAgentPrompt")
            } else {
                UserDefaults.standard.removeObject(forKey: "globalAgentPrompt")
            }
        }
        UserDefaults.standard.set("Use English.", forKey: "globalAgentPrompt")

        let appState = AppState(startBackgroundServices: false)
        var project = Project(name: "Prompts", path: "/tmp/rxcode-prompts-\(UUID().uuidString)")
        project.customPrompt = "Use SwiftUI."
        appState.projects = [project]

        for provider in [AgentProvider.claudeCode, .codex] {
            let backend = MockAgentBackend(provider: provider)
            appState.agentBackendOverrides[provider] = backend
            _ = try await appState.sendCrossProject(
                projectId: project.id,
                threadId: nil,
                prompt: "Build the view.",
                agentProvider: provider,
                waitForResponse: true,
                timeoutSeconds: 10,
                includeIDEMCP: false
            )

            let requests = await backend.receivedRequests
            let request = try XCTUnwrap(requests.last)
            let context = provider == .claudeCode ? request.extraSystemPrompt : request.prompt
            XCTAssertTrue(context?.contains("# Global instructions\n\nUse English.") == true)
            XCTAssertTrue(context?.contains("# Project instructions\n\nUse SwiftUI.") == true)
            XCTAssertTrue(request.prompt.hasSuffix("Build the view."))
        }
    }
}

private nonisolated final class AgentMailboxFixture: URLProtocol, @unchecked Sendable {
    static let agentID = UUID()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        let body: String
        switch (request.httpMethod, url.path) {
        case ("GET", "/api/v1/agent/cloud/local-agents/\(Self.agentID.uuidString)/mailbox"):
            body = """
            {"domain":"agents.example","mailbox":{"id":"box","agentId":"linked-mailbox","localPart":"mail",
            "domain":"agents.example","address":"mail@agents.example","status":"active"}}
            """
        case ("POST", "/api/v1/agent/cloud/agents/linked-mailbox/emails"):
            let input = request.httpBodyStream ?? InputStream(data: request.httpBody ?? Data())
            input.open()
            defer { input.close() }
            let sent = try? JSONSerialization.jsonObject(with: input) as? [String: String]
            XCTAssertEqual(sent, ["to": "owner@example.com", "subject": "Recap", "text": "Hello"])
            body = """
            {"email":{"id":"sent1","direction":"outbound","fromAddress":"mail@agents.example",
            "toAddresses":["owner@example.com"],"subject":"Recap","textBody":"Hello",
            "status":"sent","createdAt":"2026-12-12T17:00:00Z"}}
            """
        default:
            XCTFail("Unexpected mailbox request \(url)")
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
