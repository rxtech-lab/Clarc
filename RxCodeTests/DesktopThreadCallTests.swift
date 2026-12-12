import AppKit
import AVFoundation
import RxAgentCore
import RxAgentVoice
import RxCodeCore
import RxCodeSync
import XCTest
@testable import RxCode

@MainActor
final class DesktopThreadCallTests: XCTestCase {
    func fixture(sessionID: String = UUID().uuidString) -> (AppState, RxCodeCore.Project, String, MockAgentBackend) {
        let app = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let project = RxCodeCore.Project(name: "Voice test", path: FileManager.default.temporaryDirectory.path)
        let id = sessionID
        let summary = ChatSession.Summary(id: id, projectId: project.id, title: "Call verification",
                                          createdAt: .now, updatedAt: .now, isPinned: false, agentProvider: .codex,
                                          permissionMode: .default, origin: .codexAppServer, skipHooks: true)
        app.projects = [project]
        app.allSessionSummaries = [summary]
        app.threadStore.upsert(summary)
        let backend = MockAgentBackend(provider: .codex)
        app.agentBackendOverrides[.codex] = backend
        return (app, project, id, backend)
    }

    func testLocalSpeechContinuesInCallWithoutWritingTextHistory() async throws {
        let (app, project, id, backend) = fixture()
        let voiceID = UUID().uuidString
        let typed = ChatMessage(role: .user, content: "A typed question")
        app.updateState(id) { $0.messages = [typed] }
        for reply in ["First spoken reply", "Second spoken reply"] {
            await backend.enqueueScript([.systemInit(sessionId: voiceID), .assistantText(reply), .result(sessionId: voiceID)],
                                        forCwd: project.path)
        }
        let responder = ThreadVoiceResponder(app: app, projectID: project.id, threadID: id, provider: .codex)
        let first = try await responder.respond(to: "First spoken question")
        await expect(first, toSay: "First spoken reply", responder: responder)
        let second = try await responder.respond(to: "Second spoken question")
        await expect(second, toSay: "Second spoken reply", responder: responder)
        await responder.close()
        let requests = await backend.receivedRequests
        XCTAssertEqual(requests.map(\.sessionId), [nil, voiceID])
        XCTAssertNotEqual(requests.first?.clientSessionKey, id)
        XCTAssertEqual(requests.last?.history.map(\.content), [typed.content, "First spoken question", "First spoken reply"])
        XCTAssertEqual(app.stateForSession(id).messages.map(\.id), [typed.id])
        XCTAssertTrue(app.threadStore.loadQueue(sessionKey: id).isEmpty)
        XCTAssertNil(app.sessionStates[voiceID])
        let persistence = try XCTUnwrap(app.persistence as? MockAppStatePersistence)
        let saves = await persistence.savedSessions()
        XCTAssertTrue(saves.isEmpty)
    }

    func testAgentSpeechUsesConversationToolsAndSpokenReplies() async throws {
        let (app, project, id, backend) = fixture()
        app.agentProfiles = [AgentProfile(id: project.id, name: "Atlas", voiceMode: .localPipeline, workingDirectory: project.path)]
        await backend.enqueueScript([.systemInit(sessionId: "voice"), .assistantText("Done."), .result(sessionId: "voice")],
                                    forCwd: project.path)
        let responder = ThreadVoiceResponder(app: app, projectID: project.id, threadID: id, provider: .codex)
        let stream = try await responder.respond(to: "Remember my preference.")
        await expect(stream, toSay: "Done.", responder: responder)
        let requests = await backend.receivedRequests
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(request.toolPolicy.role, .mainAgent)
        XCTAssertTrue(request.prompt.contains("live voice call"))
        XCTAssertFalse(request.prompt.contains("plain reply text is private"))
        let bridge = try XCTUnwrap(request.ideBridgeCommand)
        try await checkAgentVoiceTools(app: app, agentID: project.id, command: bridge.command, args: bridge.args)
        await responder.close()
    }

    func testLocalModelVoiceToolsCreateOneOffTaskAndRejectStaleCalls() async throws {
        let (app, project, id, _) = fixture()
        app.agentProfiles = [AgentProfile(id: project.id, name: "Atlas", voiceMode: .localPipeline, workingDirectory: project.path)]
        app.allSessionSummaries[0].agentProvider = .localAgent
        let preflight = await app.resolveStreamPreflight(
            streamId: UUID(), prompt: "Remind me tomorrow", cwd: project.path, cliSessionId: nil, sessionKey: id,
            voiceCallKey: UUID().uuidString, agentProvider: .localAgent, model: nil, effort: nil, permissionMode: .default,
            registerMode: .default, projectId: project.id, includeIDEMCP: true, includePriorContext: false, streamStart: .now
        )
        let tools = try XCTUnwrap(preflight.inProcessTools)
        XCTAssertTrue(tools.tools.contains { $0.name == "ide__agent_memory" })
        XCTAssertTrue(tools.tools.contains { $0.name == "ide__agent_schedule" })
        let due = Date.now.addingTimeInterval(86400).ISO8601Format()
        _ = try await tools.call("ide__agent_schedule", .object([
            "action": .string("create"), "name": .string("Tomorrow"), "prompt": .string("Review notes."),
            "run_at": .string(due)
        ]))
        XCTAssertEqual(app.agentSchedules(project.id).first?.dueAt?.ISO8601Format(), due)
        app.allSessionSummaries[0].isArchived = true
        do {
            _ = try await tools.call("ide__agent_memory", .object(["action": .string("add"), "content": .string("Stale")]))
            XCTFail("Stale in-process voice tools must stop working.")
        } catch IDEToolError.notSupported {
            XCTAssertTrue(app.agentMemory(project.id).isEmpty)
        }
    }

    /// Use the same stdio bridge as a provider, including discovery and result delivery.
    func checkAgentVoiceTools(app: AppState, agentID: UUID, command: String, args: [String]) async throws {
        let connection = MCPAppConnection(detail: .init(name: "rxcode-ide", scope: .user, transport: .stdio,
                                                        url: nil, command: command, args: args, env: [:]))
        let names = try await connection.nativeToolDescriptors().compactMap { $0["name"]?.stringValue }
        XCTAssertTrue(names.contains("ide__agent_schedule"))
        XCTAssertTrue(names.contains("ide__agent_memory"))
        XCTAssertFalse(names.contains("ide__agent_run_background_task"))
        for (kind, content) in [("preference", "Use metric units."), ("note", "Bring the blue folder.")] {
            let result = try await connection.callNativeTool("ide__agent_memory", arguments: [
                "action": .string("add"), "kind": .string(kind), "content": .string(content)
            ], forModel: true)
            XCTAssertTrue(result["content"]?.arrayValue?.first?["text"]?.stringValue?.contains("saved") == true)
            XCTAssertTrue(app.agentMemory(agentID).contains { $0.kind.rawValue == kind && $0.content == content })
        }
        let created = try await connection.callNativeTool("ide__agent_schedule", arguments: [
            "action": .string("create"), "name": .string("Daily brief"), "prompt": .string("Summarize open tasks."),
            "cron": .string("0 9 * * *")
        ], forModel: true)
        XCTAssertTrue(created["content"]?.arrayValue?.first?["text"]?.stringValue?.contains("created") == true)
        XCTAssertEqual(app.agentSchedules(agentID).map(\.cronExpression), ["0 9 * * *"])
        app.allSessionSummaries[0].isArchived = true
        defer { app.allSessionSummaries[0].isArchived = false }
        do {
            _ = try await connection.callNativeTool("ide__agent_memory", arguments: [
                "action": .string("add"), "content": .string("Stale call")
            ])
            XCTFail("An archived conversation must reject further voice actions.")
        } catch {
            XCTAssertEqual(app.agentMemory(agentID).count, 2)
        }
    }

    private func expect(_ stream: AsyncStream<AgentEvent>, toSay reply: String, responder: ThreadVoiceResponder) async {
        let finished = expectation(description: "The bound turn returns its own final reply")
        let task = Task {
            var spoken = ""
            for await event in stream {
                if case .textDelta(let part) = event { spoken += part }
                if case .failed(let error) = event { XCTFail(error.description) }
            }
            XCTAssertEqual(spoken, reply)
            finished.fulfill()
        }
        await fulfillment(of: [finished], timeout: 15)
        task.cancel()
        await responder.cancel()
    }

    func testSpokenTurnWaitsForTheSameToolApprovalAsChat() async throws {
        let (app, project, id, backend) = fixture()
        let window = WindowState()
        window.selectedProject = project
        window.currentSessionId = id
        app.registerLiveWindow(window)
        let server = app.permission
        let (token, requests) = await server.subscribe()
        let prompt = expectation(description: "The regular chat approval appeared")
        let observer = Task {
            for await request in requests {
                app.queuePermissionRequest(request)
                prompt.fulfill()
                break
            }
        }
        defer { observer.cancel() }
        let reply = "The change was approved."
        await backend.enqueueScript([
            .systemInit(sessionId: id),
            .assistantText(reply),
            .result(sessionId: id) {
                let decision = await server.requestDecision(toolUseId: "voice-approval", sessionId: id,
                                                            toolName: "Edit", toolInput: [:], mode: .default)
                XCTAssertEqual(decision, .allow)
            }
        ], forCwd: project.path)
        let responder = ThreadVoiceResponder(app: app, projectID: project.id, threadID: id, provider: .codex)
        let response = try await responder.respond(to: "Apply this edit")
        await fulfillment(of: [prompt], timeout: 5)
        await server.unsubscribe(token: token)
        let request = try XCTUnwrap(window.pendingPermissions.first)
        XCTAssertEqual(request.sessionId, id)
        XCTAssertEqual(request.id, "voice-approval")
        await app.respondToPermission(request, decision: .allow, in: window)
        await expect(response, toSay: reply, responder: responder)
        await responder.close()
        XCTAssertTrue(window.pendingPermissions.isEmpty)
    }

    func testLocalCallPresenterCreatesOneIndependentWindowWithHiddenTitleBar() throws {
        let presenter = DesktopCallWindowPresenter.shared
        let owner = DesktopCallWindow.Owner.thread(UUID())
        presenter.show(owner, title: "A specific thread")
        let window = try XCTUnwrap(presenter.window)
        defer { window.performClose(nil) }
        XCTAssertTrue(window.isVisible)
        XCTAssertNil(window.sheetParent)
        XCTAssertEqual(window.titleVisibility, .hidden)
        XCTAssertTrue(window.titlebarAppearsTransparent)
        XCTAssertTrue(window.styleMask.contains(.fullSizeContentView))
        presenter.show(owner, title: "A specific thread")
        XCTAssertIdentical(presenter.window, window)
        window.performClose(nil)
        XCTAssertNil(presenter.window)
    }

    func testWebRTCAudioRoundTripResamplesWithoutStartingMacHardware() async throws {
        let baseline = LocalCallAudioMetrics.snapshot
        let mac = PairedVoiceAudioDriver(), phone = PairedVoiceAudioDriver()
        let macFormat = VoicePCMFormat(sampleRate: 16_000, channels: 1)
        let phoneFormat = VoicePCMFormat(sampleRate: 24_000, channels: 1)
        let macFrames = try await mac.start(format: macFormat)
        let phoneFrames = try await phone.start(format: phoneFormat)
        var relay: VoiceCallMedia.Relay?
        let env = ProcessInfo.processInfo.environment
        if env["RXCODE_TEST_VOICE_RELAY_ONLY"] == "1" {
            relay = try .init(urls: [XCTUnwrap(env["RXCODE_TEST_VOICE_TURN_URL"])],
                              username: XCTUnwrap(env["RXCODE_TEST_VOICE_TURN_USER"]),
                              credential: XCTUnwrap(env["RXCODE_TEST_VOICE_TURN_PASSWORD"]),
                              expiresAt: .now.addingTimeInterval(60))
        }
        var macPeer: PairedVoicePeer?, phonePeer: PairedVoicePeer?
        let ready = expectation(description: "Both audio-only peers connected")
        ready.expectedFulfillmentCount = 2
        macPeer = try PairedVoicePeer(factory: mac.device.makeFactory, relay: relay, signal: { signal in
            Task { do { try await phonePeer?.apply(signal) } catch { XCTFail(error.localizedDescription) } }
        }, changed: { state in if state == .connected { ready.fulfill() } })
        phonePeer = try PairedVoicePeer(factory: phone.device.makeFactory, relay: relay, signal: { signal in
            Task { do { try await macPeer?.apply(signal) } catch { XCTFail(error.localizedDescription) } }
        }, changed: { state in if state == .connected { ready.fulfill() } })
        defer {
            mac.stop(); phone.stop()
            macPeer?.close(); phonePeer?.close()
            macPeer = nil; phonePeer = nil
            mac.device.shutdown(); phone.device.shutdown()
        }
        try await macPeer?.offer(relay: relay)
        await fulfillment(of: [ready], timeout: 15)
        macPeer?.setSending(true)
        phonePeer?.setSending(true)
        mac.setCaptureEnabled(true)
        phone.setCaptureEnabled(true)
        let macHeard = expectation(description: "Decoded phone PCM reached the engine at 16 kHz")
        let phoneHeard = expectation(description: "Resampled assistant PCM reached the phone")
        func listen(_ stream: AsyncStream<VoiceAudioFrame>, _ format: VoicePCMFormat, _ done: XCTestExpectation) -> Task<Void, Never> {
            Task {
                for await frame in stream {
                    guard frame.format == format else { XCTFail("Incorrect PCM format"); return }
                    if frame.data.withUnsafeBytes({ $0.bindMemory(to: Int16.self).contains { abs(Int($0)) > 200 } }) {
                        done.fulfill()
                        return
                    }
                }
            }
        }
        let first = listen(macFrames, macFormat, macHeard), second = listen(phoneFrames, phoneFormat, phoneHeard)
        defer { first.cancel(); second.cancel() }
        let wave = (0..<16_000).map { Int16(10_000 * sin(2 * .pi * 440 * Double($0) / 16_000)) }
        let frame = try VoiceAudioFrame(data: wave.withUnsafeBytes { Data($0) }, format: macFormat)
        try mac.play(frame)
        try phone.play(frame)
        await fulfillment(of: [macHeard, phoneHeard], timeout: 8)
        if relay != nil {
            for peer in [macPeer, phonePeer] {
                let types = await peer?.selectedCandidateTypes()
                XCTAssertEqual(types?.local, "relay")
                XCTAssertEqual(types?.remote, "relay")
            }
        }
        mac.setCaptureEnabled(false)
        XCTAssertNil(mac.device.receivePCM)
        mac.flush()
        XCTAssertGreaterThan(mac.transmittedDuration, .zero)
        XCTAssertEqual(mac.heardDuration, .zero)
        XCTAssertEqual(LocalCallAudioMetrics.snapshot, baseline)
    }

    private final class CalendarStub: CalendarAvailabilityChecking {
        var availability: CallAvailability = .unknown
        func current(at date: Date) async -> CallAvailability { availability }
    }

    private func withCallbackHost(
        _ test: (AppState, AgentProfile, String, DesktopVoiceCallHost, CalendarStub) async throws -> Void
    ) async rethrows {
        let workspaces = WorkspaceManager()
        let app = workspaces.frontmostAppState
        let sync = MobileSyncService()
        let previous = MobileSyncService.shared.voiceCalls
        let host = DesktopVoiceCallHost(sync: sync)
        host.install(workspaces: workspaces)
        host.onChange = { _ in }
        host.deliverInvitation = { _, _ in }
        MobileSyncService.shared.voiceCalls = host
        defer {
            if let id = host.active?.invitation.id { host.end(id) }
            MobileSyncService.shared.voiceCalls = previous
            withExtendedLifetime((workspaces, sync)) {}
        }
        sync.pairedDevices = [.init(pubkeyHex: String(repeating: "a1", count: 32), displayName: "Test iPhone",
                                    platform: "ios", voiceCalls: .init(outgoing: true, incoming: true), pairedAt: .now)]
        let agent = AgentProfile(name: "Caller", voiceMode: .localPipeline, callsPhone: true)
        let own = ChatSession(id: UUID().uuidString, projectId: agent.id, title: "Caller", agentProvider: .codex)
        app.agentProfiles = [agent]
        app.allSessionSummaries.append(own.summary)
        let calendar = CalendarStub()
        calendar.availability = .free
        app.calendarAvailability = calendar
        try await test(app, agent, own.id, host, calendar)
    }

    func testScheduledCallUsesOwnerAndRejectsDuplicateOrStaleContact() async throws {
        try await withCallbackHost { app, agent, owner, host, calendar in
            let name = IDEToolRegistry.callUserTool.name
            let args = RxCodeCore.JSONValue.object(["message": .string("Time for our call.")])
            let delivery = AgentJob.Delivery(kind: .assignment, text: "Call me once.")
            let worker = "pending-\(delivery.id.uuidString)"
            var job = AgentJob(agentId: agent.id, kind: .scheduled, title: "Call", prompt: delivery.text,
                               status: .running, sessionKey: worker, scheduleId: UUID())
            job.workerProjectId = agent.subagentProjectId
            job.record(delivery)
            job.deliveries[0].state = .sending
            app.agentJobs = [job]
            app.updateState(worker) { $0.activeStreamId = delivery.id }
            let tools = await app.ideAvailableTools(forSession: worker)
            XCTAssertTrue(tools.contains { $0.name == name })
            XCTAssertFalse(tools.contains { $0.name == IDEToolRegistry.agentNotifyUserTool.name })
            let local = await app.inProcessAgentTools(sessionKey: worker, role: .helper)
            XCTAssertTrue(local.tools.contains { $0.name == name })
            let prompt = app.assignmentPromptContext(turnID: delivery.id, provider: .codex, sessionKey: worker, hasIDETools: true)
            XCTAssertTrue(prompt.contains(name))
            let target = try XCTUnwrap(DesktopThreadCall.shared.target(for: owner, app: app))
            _ = try await local.call(name, args)
            let invite = try XCTUnwrap(host.active?.invitation)
            XCTAssertEqual(invite.conversation, target.conversation)
            XCTAssertNil(host.messageForAnsweredCall(target.conversation))
            host.receive(.action(id: invite.id, action: .answer), from: try XCTUnwrap(invite.endpoints.first))
            let context = app.agentPromptContext(projectId: agent.id, sessionKey: owner, provider: .codex,
                                                 model: nil, hasIDETools: true, forVoiceCall: true)
            XCTAssertTrue(context.contains("Time for our call."))
            host.end(invite.id)
            XCTAssertNil(host.messageForAnsweredCall(target.conversation))
            let continuation = UUID()
            app.linkContinuation(continuation, of: delivery.id)
            app.updateState(worker) { $0.activeStreamId = continuation }
            let second = try await app.ideHandleToolCall(name: name, arguments: args, sessionKey: worker)
            XCTAssertTrue(second["content"]?.arrayValue?.first?["text"]?.stringValue?.contains("not_sent") == true)
            XCTAssertNil(host.active)
            XCTAssertTrue(app.agentProfiles[0].phoneMessages.isEmpty)

            app.agentJobs[0].status = .cancelled
            XCTAssertThrowsError(try app.checkToolRole(name, sessionKey: worker))
            app.agentJobs[0].status = .running
            app.agentJobs[0].kind = .subagent
            XCTAssertThrowsError(try app.checkToolRole(name, sessionKey: worker))
            app.agentJobs[0].kind = .scheduled
            app.agentProfiles[0].callsPhone = false
            XCTAssertTrue(app.voiceCallTools(forSession: worker).isEmpty)
            do {
                _ = try await local.call(name, args)
                XCTFail("An existing tool must respect revoked phone access.")
            } catch IDEToolError.notSupported {}
            app.agentProfiles[0].callsPhone = true
            var next = AgentJob.Delivery(kind: .assignment, text: delivery.text)
            next.state = .accepted
            app.agentJobs[0].deliveries = [next]
            app.updateState(worker) { $0.activeStreamId = next.id }
            calendar.availability = .unknown
            _ = try await app.ideHandleToolCall(name: name, arguments: args, sessionKey: worker)
            XCTAssertEqual(app.agentProfiles[0].phoneMessages.map(\.sessionID), [owner])
            XCTAssertNil(host.active)
        }
    }

    func testVoiceCallbackWaitsForHangupAndRunsOnce() async throws {
        try await withCallbackHost { app, agent, owner, host, _ in
            let call = DesktopThreadCall.shared
            let target = try XCTUnwrap(call.target(for: owner, app: app))
            let original = call.connect
            call.connect = { _ in }
            defer { call.connect = original }
            await call.start(target, app: app, audio: PairedVoiceAudioDriver())
            let tools = AgentVoiceTools(app: app, agentID: agent.id)
            let delivered = expectation(description: "Callback after hangup")
            host.deliverInvitation = { invite, _ in
                XCTAssertEqual(invite.conversation, target.conversation)
                delivered.fulfill()
            }
            do {
                for _ in 0..<2 {
                    let result = try await tools.ideHandleToolCall(
                        name: IDEToolRegistry.callUserTool.name, arguments: .object(["message": .string("Calling back.")]),
                        sessionKey: owner
                    )
                    XCTAssertTrue(result["content"]?.arrayValue?.first?["text"]?.stringValue?.contains("queued") == true)
                }
                XCTAssertNil(host.active)
            } catch {
                await call.end()
                throw error
            }
            await call.end()
            await fulfillment(of: [delivered], timeout: 2)
            XCTAssertEqual(host.active?.phase, .ringing)
            XCTAssertTrue(app.agentProfiles[0].phoneMessages.isEmpty)
        }
    }

    func testAgentCallToolUsesItsProfileAndPairedPhoneCapabilities() async throws {
        let workspaces = WorkspaceManager()
        let app = workspaces.frontmostAppState
        let sync = MobileSyncService()
        let previousDevices = sync.pairedDevices
        let previousHost = MobileSyncService.shared.voiceCalls
        let host = DesktopVoiceCallHost(sync: sync)
        host.install(workspaces: workspaces)
        host.onChange = { _ in }
        MobileSyncService.shared.voiceCalls = host
        defer {
            if let id = host.active?.invitation.id { host.end(id) }
            MobileSyncService.shared.voiceCalls = previousHost
            sync.pairedDevices = previousDevices
            sync.savePairedDevices()
        }
        let agent = AgentProfile(name: "Caller", callsPhone: false)
        app.agentProfiles = [agent]
        let own = ChatSession(id: UUID().uuidString, projectId: agent.id, title: "Enabled agent", agentProvider: .codex)
        let other = ChatSession(id: UUID().uuidString, projectId: app.globalChatProject.id, title: "Other agent", agentProvider: .codex)
        app.allSessionSummaries.append(contentsOf: [own.summary, other.summary])
        let target = VoiceCallConversation.thread(projectID: own.projectId, sessionID: own.id, provider: .codex,
                                                   workspaceID: app.activeWorkspace.id)
        let permitted = PairedDevice(pubkeyHex: String(repeating: "a1", count: 32), displayName: "Enabled iPhone",
                                     platform: "ios", voiceCalls: .init(outgoing: true, incoming: true), pairedAt: .now)
        let unpairedID = String(repeating: "b2", count: 32)
        var oldPhone = permitted
        oldPhone.pubkeyHex = String(repeating: "c3", count: 32)
        oldPhone.voiceCalls = nil
        sync.pairedDevices = [permitted, oldPhone]
        sync.pairedDevices[0].allowedCallConversations = [target, .thread(projectID: other.projectId, sessionID: other.id, provider: .codex, workspaceID: app.activeWorkspace.id)]
        XCTAssertTrue(app.voiceCallTools(forSession: own.id).isEmpty)
        let delivery = expectation(description: "Host invitation committed before delivery")
        host.deliverInvitation = { invite, recipients in
            XCTAssertEqual(host.active?.invitation.id, invite.id)
            XCTAssertEqual(recipients, [permitted.id])
            delivery.fulfill()
        }
        XCTAssertNil(host.inviteAgent(target))
        app.agentProfiles[0].callsPhone = true
        XCTAssertEqual(host.allowedEndpoints(for: target), [permitted.id])
        XCTAssertEqual(app.voiceCallTools(forSession: own.id).map(\.name), [IDEToolRegistry.callUserTool.name])
        XCTAssertTrue(app.voiceCallTools(forSession: other.id).isEmpty)
        for (session, arguments) in [(other.id, RxCodeCore.JSONValue.object([:])), (own.id, .object(["thread": .string(other.id)]))] {
            do {
                _ = try await app.ideHandleToolCall(name: IDEToolRegistry.callUserTool.name, arguments: arguments, sessionKey: session)
                XCTFail("A different thread cannot use or redirect this grant")
            } catch is IDEToolError {}
        }
        XCTAssertNil(host.active)
        let calendar = CalendarStub()
        app.calendarAvailability = calendar
        let arguments = RxCodeCore.JSONValue.object(["message": .string("Your helper needs you.")])
        for availability in [CallAvailability.unknown, .busy(until: .now.addingTimeInterval(60))] {
            calendar.availability = availability
            _ = try await app.ideHandleToolCall(name: IDEToolRegistry.callUserTool.name, arguments: arguments, sessionKey: own.id)
            XCTAssertNil(host.active)
        }
        calendar.availability = .free
        _ = try await app.ideHandleToolCall(name: IDEToolRegistry.callUserTool.name, arguments: arguments, sessionKey: own.id)
        await fulfillment(of: [delivery], timeout: 2)
        let invite = try XCTUnwrap(host.active?.invitation)
        XCTAssertEqual(invite.conversation, target)
        XCTAssertEqual(invite.endpoints, [permitted.id])
        host.receive(.action(id: invite.id, action: .answer), from: unpairedID)
        XCTAssertEqual(host.active?.phase, .ringing)
        #if DEBUG
        host.holdAnswersForTesting(invite.id)
        host.receive(.action(id: invite.id, action: .answer), from: permitted.id)
        XCTAssertEqual(host.active?.phase, .ringing)
        host.end(invite.id)
        host.releaseAnswersForTesting(invite.id)
        XCTAssertEqual(host.lastEnded?.phase, .ended(.cancelled))
        #endif
        app.agentProfiles[0].callsPhone = false
        host.receive(.action(id: invite.id, action: .answer), from: permitted.id)
        XCTAssertNil(host.active)
        XCTAssertEqual(host.lastEnded?.invitation.id, invite.id)
        XCTAssertTrue(app.voiceCallTools(forSession: own.id).isEmpty)
    }

    func testRingingThreadStaysInItsWorkspaceWhenAnotherWorkspaceOpensTheSameSession() throws {
        let workspaces = WorkspaceManager()
        let first = workspaces.frontmostAppState
        let registry = workspaces.core.workspaceRegistry
        let secondID = registry.createWorkspace(name: "Second call workspace").active.id
        defer {
            _ = registry.deleteWorkspace(id: secondID)
            workspaces.markFrontmost(first.activeWorkspace.id)
        }
        let second = workspaces.appState(for: secondID)
        let sessionID = UUID().uuidString
        let agent = AgentProfile(name: "Bello")
        let projectID = agent.id
        first.agentProfiles = [agent]
        second.agentProfiles = [agent]
        second.agentProfiles[0].callsPhone = false
        let original = ChatSession(id: sessionID, projectId: projectID, title: "Hello", agentProvider: .codex)
        first.allSessionSummaries.append(original.summary)
        let legacy = VoiceCallConversation.thread(projectID: projectID, sessionID: sessionID, provider: .codex)
        let target = try XCTUnwrap(legacy.inWorkspace(first.activeWorkspace.id))
        let other = try XCTUnwrap(legacy.inWorkspace(secondID))
        let sync = MobileSyncService()
        let host = DesktopVoiceCallHost(sync: sync)
        host.install(workspaces: workspaces)
        host.onChange = { _ in }
        host.deliverInvitation = { _, _ in }
        var phone = PairedDevice(pubkeyHex: String(repeating: "a1", count: 32), displayName: "iPhone", platform: "ios",
                                 voiceCalls: .init(outgoing: true, incoming: true), pairedAt: .now)
        phone.allowedCallConversations = [legacy]
        XCTAssertFalse(host.hasPermission(for: target, on: phone))
        phone.allowedCallConversations = [target]
        sync.pairedDevices = [phone]
        let invite = try XCTUnwrap(host.inviteAgent(target))
        defer { host.end(invite.id) }

        let copy = ChatSession(id: sessionID, projectId: projectID, title: "Other thread", agentProvider: .codex)
        second.allSessionSummaries.append(copy.summary)
        workspaces.markFrontmost(secondID)
        XCTAssertTrue(host.media?.resolve(target)?.0 === first)
        XCTAssertTrue(host.media?.resolve(other)?.0 === second)
        XCTAssertNil(host.media?.resolve(legacy))
        XCTAssertTrue(host.allowedEndpoints(for: other).isEmpty)
        phone.allowedCallConversations = [legacy]
        XCTAssertFalse(host.hasPermission(for: other, on: phone))
        host.receive(.action(id: invite.id, action: .answer), from: phone.id)
        let accepted = try XCTUnwrap(host.active)
        XCTAssertEqual(accepted.phase, .accepted(endpoint: phone.id))
        XCTAssertEqual(accepted.invitation.title, agent.name)
        XCTAssertEqual(accepted.invitation.agentProfileID, agent.id)
        XCTAssertEqual(accepted.invitation.avatar, VoiceCallAvatar(symbol: agent.symbol, colorHex: agent.colorHex, png: nil))
        XCTAssertTrue(host.media?.resolve(accepted.invitation.conversation)?.0 === first)
        sync.pairedDevices[0].voiceCalls = .init(outgoing: true, incoming: false)
        host.receive(.action(id: invite.id, action: .end), from: phone.id)
        XCTAssertNil(host.active)
        XCTAssertEqual(host.lastEnded?.phase, .ended(.hungUp))
    }

    func testPhoneCanDialAThreadByAnotherNameButNotAnUnknownThreadOrOutdatedPet() {
        let workspaces = WorkspaceManager()
        let app = workspaces.frontmostAppState
        let sync = MobileSyncService()
        let previousDevices = sync.pairedDevices
        let host = DesktopVoiceCallHost(sync: sync)
        host.install(workspaces: workspaces)
        host.onChange = { _ in }
        let phone = PairedDevice(pubkeyHex: String(repeating: "a1", count: 32), displayName: "iPhone", platform: "ios",
                                 voiceCalls: .init(outgoing: true, incoming: true), pairedAt: .now)
        sync.pairedDevices = [phone]
        defer { sync.pairedDevices = previousDevices }
        let thread = ChatSession(id: UUID().uuidString, projectId: app.globalChatProject.id, title: "Hello", agentProvider: .codex)
        app.allSessionSummaries.append(thread.summary)
        func dial(_ conversation: VoiceCallConversation) -> VoiceCallInvitation {
            let invite = VoiceCallInvitation(origin: .phone, host: sync.localPublicKeyHex, endpoints: [phone.id],
                                             conversation: conversation, title: "Agent name", expiresAt: .now.addingTimeInterval(30))
            host.receive(.dial(invite), from: phone.id)
            return invite
        }

        let call = dial(.thread(projectID: thread.projectId, sessionID: thread.id, provider: .codex))
        XCTAssertEqual(host.active?.invitation.id, call.id)
        XCTAssertEqual(host.active?.phase, .accepted(endpoint: phone.id))
        host.end(call.id)

        _ = dial(.thread(projectID: thread.projectId, sessionID: "missing", provider: .codex))
        XCTAssertNil(host.active)
        _ = dial(.pet(scope: PetController.shared.voiceHistoryScope(in: app)))
        XCTAssertNil(host.active)
    }

    func testBothPairedCallDirectionsStartAndStopWithoutMacAudioHardware() async throws {
        let pet = PetController.shared
        let previousWorkspace = pet.workspaceManager
        let previousConfiguration = pet.configuration
        let workspaces = WorkspaceManager()
        let app = workspaces.frontmostAppState
        let sync = MobileSyncService.shared
        let previousHost = sync.voiceCalls
        let previousPhones = sync.pairedDevices
        let host = DesktopVoiceCallHost(sync: sync)
        let phone = String(repeating: "a1", count: 32)
        sync.voiceCalls = host
        sync.pairedDevices = [.init(pubkeyHex: phone, displayName: "Test iPhone", platform: "ios",
                                    voiceCalls: .init(outgoing: true, incoming: true), pairedAt: .now)]
        pet.configuration.voiceMode = .localPipeline
        pet.configuration.speechLocaleIdentifier = "en-US"
        pet.configuration.agentProfileId = nil
        // The call test starts the pipeline without submitting an agent turn.
        // An enabled fixture keeps readiness independent of installed CLIs.
        pet.configuration.customAgent = .init(provider: .acp)
        app.acpClients = [.init(displayName: "Voice test", launch: .binary(path: "/usr/bin/true", args: [], env: [:]))]
        let (utterances, input) = AsyncStream<String>.makeStream()
        defer { input.finish() }
        let recognizer = LocalSpeechRecognizerAdapter(inputFormat: .init(sampleRate: 16_000, channels: 1),
                                                      start: { utterances }, append: { _ in }, discard: {}, stop: {})
        host.install(workspaces: workspaces, recognizer: recognizer)
        host.deliverInvitation = { _, _ in }
        defer {
            if let id = host.active?.invitation.id { host.end(id) }
            sync.voiceCalls = previousHost
            sync.pairedDevices = previousPhones
            pet.workspaceManager = previousWorkspace
            pet.configuration = previousConfiguration
        }

        let project = RxCodeCore.Project(name: "Paired call test", path: FileManager.default.temporaryDirectory.path)
        let sessionID = UUID().uuidString
        let thread = ChatSession.Summary(id: sessionID, projectId: project.id, title: "Paired thread", createdAt: .now,
                                         updatedAt: .now, isPinned: false, agentProvider: .codex, origin: .codexAppServer)
        app.projects.append(project)
        app.allSessionSummaries.append(thread)
        let scope = pet.voiceHistoryScope(in: app)
        sync.pairedDevices[0].allowedCallConversations = [.pet(scope: scope)]
        let baseline = LocalCallAudioMetrics.snapshot
        for origin in [VoiceCallOrigin.phone, .agent] {
            let invite: VoiceCallInvitation
            switch origin {
            case .phone:
                invite = .init(origin: origin, host: sync.localPublicKeyHex, endpoints: [phone],
                               conversation: .thread(projectID: project.id, sessionID: sessionID, provider: .codex),
                               title: thread.title, expiresAt: .now.addingTimeInterval(30))
                host.receive(.dial(invite), from: phone)
            case .agent:
                invite = try XCTUnwrap(host.inviteAgent(.pet(scope: scope)))
                #if DEBUG
                host.holdAnswersForTesting(invite.id)
                #endif
                host.receive(.action(id: invite.id, action: .answer), from: phone)
                #if DEBUG
                XCTAssertEqual(host.active?.phase, .ringing)
                host.releaseAnswersForTesting(invite.id)
                #endif
            }
            XCTAssertNil(DesktopCallWindowPresenter.shared.window)
            XCTAssertEqual(host.active?.phase, .accepted(endpoint: phone))
            let deadline = ContinuousClock.now.advanced(by: .seconds(12))
            while DesktopThreadCall.shared.session?.lifecycle != .active && pet.voiceSession?.lifecycle != .active
                    && host.active != nil && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            if origin == .phone {
                XCTAssertEqual(DesktopThreadCall.shared.session?.lifecycle, .active)
                XCTAssertTrue(DesktopThreadCall.shared.usesPhoneAudio)
            } else {
                XCTAssertEqual(pet.voiceSession?.lifecycle, .active)
                XCTAssertEqual(pet.remoteVoiceCallID, invite.id)
            }
            XCTAssertNil(DesktopCallWindowPresenter.shared.window)
            pet.playVoiceConnectedSound()
            pet.refreshToolSounds()
            host.end(invite.id)
            let stoppingDeadline = ContinuousClock.now.advanced(by: .seconds(5))
            while host.media?.available != true, ContinuousClock.now < stoppingDeadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(host.lastEnded?.invitation.id, invite.id)
            XCTAssertEqual(host.media?.available, true)
            XCTAssertEqual(LocalCallAudioMetrics.snapshot, baseline)
        }
    }

}
