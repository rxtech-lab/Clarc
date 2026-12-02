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
    private func fixture(sessionID: String = UUID().uuidString) -> (AppState, RxCodeCore.Project, String, MockAgentBackend) {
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

    func testTwoFinalUtterancesUseBoundThreadAndWaitForTheQueuedReply() async throws {
        let (app, project, id, backend) = fixture()
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        await backend.enqueueScript([.systemInit(sessionId: id), .assistantText("Earlier typed reply"),
                                     .result(sessionId: id) { for await _ in gate { break } }], forCwd: project.path)
        for reply in ["First spoken reply", "Second spoken reply"] {
            await backend.enqueueScript([.systemInit(sessionId: id), .assistantText(reply), .result(sessionId: id)],
                                        forCwd: project.path)
        }
        let window = WindowState()
        window.selectedProject = project
        window.currentSessionId = id
        let startingTurn = await app.sendPrompt("A typed question", in: window)
        XCTAssertNotNil(startingTurn)
        let responder = ThreadVoiceResponder(app: app, projectID: project.id, threadID: id, provider: .codex)
        let first = try await responder.respond(to: "First spoken question")
        XCTAssertEqual(app.threadStore.loadQueue(sessionKey: id).map(\.text), ["First spoken question"])
        window.selectedProject = RxCodeCore.Project(name: "Other project", path: "/tmp/other")
        window.currentSessionId = "unrelated"
        release.finish()
        await expect(first, toSay: "First spoken reply", responder: responder)
        let second = try await responder.respond(to: "Second spoken question")
        await expect(second, toSay: "Second spoken reply", responder: responder)
        let requests = await backend.receivedRequests
        XCTAssertEqual(requests.map(\.sessionId), [id, id, id])
        XCTAssertTrue(requests.allSatisfy { $0.cwd == project.path })
        XCTAssertEqual(app.stateForSession(id).messages.filter { $0.role == .user }.map(\.content),
                       ["A typed question", "First spoken question", "Second spoken question"])
        XCTAssertTrue(app.stateForSession("unrelated").messages.isEmpty)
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

    func testAgentCallToolIsScopedToItsThreadAndOptedInPairings() async throws {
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
        let own = ChatSession(id: UUID().uuidString, projectId: app.globalChatProject.id, title: "Enabled agent", agentProvider: .codex)
        let other = ChatSession(id: UUID().uuidString, projectId: own.projectId, title: "Other agent", agentProvider: .codex)
        app.allSessionSummaries.append(contentsOf: [own.summary, other.summary])
        let target = VoiceCallConversation.thread(projectID: own.projectId, sessionID: own.id, provider: .codex,
                                                   workspaceID: app.activeWorkspace.id)
        let permitted = PairedDevice(pubkeyHex: String(repeating: "a1", count: 32), displayName: "Enabled iPhone",
                                     platform: "ios", voiceCalls: .init(outgoing: true, incoming: true), pairedAt: .now)
        var noConsent = permitted
        noConsent.pubkeyHex = String(repeating: "b2", count: 32)
        var oldPhone = permitted
        oldPhone.pubkeyHex = String(repeating: "c3", count: 32)
        oldPhone.voiceCalls = nil
        sync.pairedDevices = [permitted, noConsent, oldPhone]
        XCTAssertTrue(app.voiceCallTools(forSession: own.id).isEmpty)
        let delivery = expectation(description: "Host invitation committed before delivery")
        host.deliverInvitation = { invite, recipients in
            XCTAssertEqual(host.active?.invitation.id, invite.id)
            XCTAssertEqual(recipients, [permitted.id])
            delivery.fulfill()
        }
        XCTAssertNil(host.inviteAgent(target))
        host.setPermission(true, for: target, on: oldPhone)
        host.setPermission(true, for: target, on: permitted)
        XCTAssertEqual(host.allowedEndpoints(for: target), [permitted.id])
        let decoder = JSONDecoder()
        XCTAssertNil(try decoder.decode(PairedDevice.self, from: JSONEncoder().encode(permitted)).allowedCallConversations)
        XCTAssertEqual(try decoder.decode(PairedDevice.self, from: JSONEncoder().encode(sync.pairedDevices[0])).allowedCallConversations, [target])
        XCTAssertEqual(app.voiceCallTools(forSession: own.id).map(\.name), [IDEToolRegistry.callUserTool.name])
        XCTAssertTrue(app.voiceCallTools(forSession: other.id).isEmpty)
        for (session, arguments) in [(other.id, RxCodeCore.JSONValue.object([:])), (own.id, .object(["thread": .string(other.id)]))] {
            do {
                _ = try await app.ideHandleToolCall(name: IDEToolRegistry.callUserTool.name, arguments: arguments, sessionKey: session)
                XCTFail("A different thread cannot use or redirect this grant")
            } catch is IDEToolError {}
        }
        XCTAssertNil(host.active)
        _ = try await app.ideHandleToolCall(name: IDEToolRegistry.callUserTool.name, arguments: .object([:]), sessionKey: own.id)
        await fulfillment(of: [delivery], timeout: 2)
        let invite = try XCTUnwrap(host.active?.invitation)
        XCTAssertEqual(invite.conversation, target)
        XCTAssertEqual(invite.endpoints, [permitted.id])
        host.receive(.action(id: invite.id, action: .answer), from: noConsent.id)
        XCTAssertEqual(host.active?.phase, .ringing)
        #if DEBUG
        host.holdAnswersForTesting(invite.id)
        host.receive(.action(id: invite.id, action: .answer), from: permitted.id)
        XCTAssertEqual(host.active?.phase, .ringing)
        host.end(invite.id)
        host.releaseAnswersForTesting(invite.id)
        XCTAssertEqual(host.lastEnded?.phase, .ended(.cancelled))
        #endif
        host.setPermission(false, for: target, on: permitted)
        host.receive(.action(id: invite.id, action: .answer), from: permitted.id)
        XCTAssertNil(host.active)
        XCTAssertEqual(host.lastEnded?.invitation.id, invite.id)
        sync.pairedDevices[0].pairedAt = permitted.pairedAt.addingTimeInterval(10)
        host.setPermission(true, for: target, on: permitted)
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
        let projectID = first.globalChatProject.id
        let original = ChatSession(id: sessionID, projectId: projectID, title: "Original thread", agentProvider: .codex)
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
        XCTAssertTrue(host.hasPermission(for: target, on: phone))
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
        XCTAssertEqual(accepted.invitation.title, original.title)
        XCTAssertTrue(host.media?.resolve(accepted.invitation.conversation)?.0 === first)
        sync.pairedDevices[0].voiceCalls = .init(outgoing: true, incoming: false)
        host.receive(.action(id: invite.id, action: .end), from: phone.id)
        XCTAssertNil(host.active)
        XCTAssertEqual(host.lastEnded?.phase, .ended(.hungUp))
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

    /// Opt in on an attended Mac. Uses real microphone input, speaker output,
    /// speech recognition and synthesis with deterministic backend replies.
    func testTwoSpokenTurnsThroughMacAudioHardware() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["RXCODE_TEST_MAC_SPOKEN_CALL"] == "1")
        let sounds = LocalCallAudioMetrics.snapshot
        let liveID = ProcessInfo.processInfo.environment["RXCODE_TEST_CODEX_CALL_SESSION"]
        let (app, project, id, backend) = fixture(sessionID: liveID ?? UUID().uuidString)
        app.agentProfiles = [AgentProfile(id: project.id, name: "Echo", voiceMode: .localPipeline, workingDirectory: project.path)]
        if liveID != nil {
            app.agentBackendOverrides.removeValue(forKey: .codex)
            await app.codex.setPermissionServer(app.permission)
        }
        let call = DesktopThreadCall()
        for reply in ["Blue bicycle.", "Green train."] {
            await backend.enqueueScript([.systemInit(sessionId: id), .assistantText(reply), .result(sessionId: id)],
                                        forCwd: project.path)
        }
        let hardware = PetController.shared.makeLocalCallAudio(for: .localPipeline)
        let target = DesktopThreadCall.Target(conversation: .thread(projectID: project.id, sessionID: id, provider: .codex),
                                              title: "Spoken call verification", projectName: project.name)
        var config = PetConfiguration()
        config.voiceMode = .localPipeline
        config.speechLocaleIdentifier = "en-US"
        await call.start(target, app: app, audio: hardware, configuration: config)
        guard let session = call.session, session.lifecycle == .active else {
            XCTFail(call.failure ?? "The call could not start.")
            return
        }
        do {
            try await speak(["Please repeat blue bicycle.", "Please repeat green train."],
                            session: session, hardware: hardware, timeout: .seconds(90))
        } catch {
            await call.end()
            throw error
        }
        let spoken = session.transcript.filter { $0.isUser && $0.isFinal }.map(\.text)
        let replies = session.transcript.filter { !$0.isUser && $0.isFinal }.map(\.text)
        XCTAssertEqual(spoken.map(Self.words), ["please repeat blue bicycle", "please repeat green train"])
        XCTAssertEqual(replies.map(Self.words), ["blue bicycle", "green train"])
        let messages = app.stateForSession(id).messages
        XCTAssertEqual(messages.filter { $0.role == .user }.map(\.content), spoken)
        XCTAssertEqual(messages.filter { $0.role == .assistant && !$0.content.isEmpty }.map(\.content), replies)
        await call.end()
        XCTAssertFalse(hardware.captureEnabled)
        XCTAssertGreaterThan(LocalCallAudioMetrics.snapshot[.ringbackStarted, default: 0], sounds[.ringbackStarted, default: 0])
        XCTAssertGreaterThan(LocalCallAudioMetrics.snapshot[.ringbackStopped, default: 0], sounds[.ringbackStopped, default: 0])
        let requests = await backend.receivedRequests
        if liveID == nil { XCTAssertEqual(requests.map(\.sessionId), [id, id]) }
    }

    func testAgentVoiceSelectionAndRealtimeHistory() async throws {
        let (app, project, id, backend) = fixture()
        let profile = AgentProfile(id: project.id, name: "Harbor", instructions: "Use short sentences.", workingDirectory: project.path)
        app.agentProfiles = [profile]
        app.updateState(id) { $0.messages = [ChatMessage(role: .user, content: "Remember the blue bicycle.")] }
        let launch = try await app.prepareAgentVoiceLaunch(projectID: project.id, thread: id, agent: profile, transport: .websocket)
        XCTAssertEqual(launch.resumeThreadID, id)
        XCTAssertTrue(launch.realtimeContext.contains("Harbor"))
        XCTAssertTrue(launch.realtimeContext.contains(profile.instructions))
        XCTAssertEqual(launch.recentConversation.map(\.text), ["Remember the blue bicycle."])
        await launch.onFinalTranscript?(true, "What color was it?")
        await launch.onFinalTranscript?(false, "Blue.")
        XCTAssertEqual(app.stateForSession(id).messages.map(\.content), ["Remember the blue bicycle.", "What color was it?", "Blue."])
        let requests = await backend.receivedRequests
        XCTAssertTrue(requests.isEmpty)
        await app.ideMCPServer.release(sessionKey: launch.sessionKey)

        let target = try XCTUnwrap(DesktopThreadCall.shared.target(for: id, app: app))
        for mode in AgentVoiceMode.allCases {
            app.agentProfiles[0].voiceMode = mode
            var config = PetConfiguration()
            config.voiceMode = mode == .codexRealtime ? .localPipeline : .codexRealtime
            let call = DesktopThreadCall()
            call.connect = { session in
                XCTAssertEqual(session.capabilities.canCancel, mode == .localPipeline)
            }
            await call.start(target, app: app, audio: PairedVoiceAudioDriver(), configuration: config)
            await call.end()
        }
    }

    func testLiveAgentRealtimeAudio() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["RXCODE_TEST_AGENT_REALTIME_CALL"] == "1")
        let (app, project, id, backend) = fixture()
        app.allSessionSummaries[0].origin = .legacyRxCode
        app.agentProfiles = [AgentProfile(id: project.id, name: "Echo", instructions: "Repeat the requested words briefly.", workingDirectory: project.path)]
        let call = DesktopThreadCall()
        let target = try XCTUnwrap(call.target(for: id, app: app))
        var config = PetConfiguration()
        config.codexTransport = .webRTC
        let audio = PetController.shared.makeLocalCallAudio(for: .codexRealtime)
        await call.start(target, app: app, audio: audio, configuration: config)
        guard let session = call.session, session.lifecycle == .active else {
            XCTFail(call.failure ?? "Realtime audio did not connect.")
            return
        }
        do {
            try await speak(["Please repeat blue bicycle.", "Please repeat green train."], session: session,
                            hardware: audio, timeout: .seconds(60))
        } catch {
            await call.end()
            throw error
        }
        await call.end()
        let messages = app.stateForSession(id).messages
        XCTAssertEqual(messages.filter { $0.role == .user }.count, 2)
        let replies = messages.filter { $0.role == .assistant }.map { Self.words($0.content) }
        XCTAssertEqual(replies.count, 2)
        XCTAssertTrue(replies.first?.contains("blue bicycle") == true, String(describing: messages.map(\.content)))
        XCTAssertTrue(replies.last?.contains("green train") == true, String(describing: messages.map(\.content)))
        let requests = await backend.receivedRequests
        XCTAssertTrue(requests.isEmpty)
    }

    func testLiveAgentRealtimeThroughPhonePeer() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["RXCODE_TEST_AGENT_REALTIME_CALL"] == "1")
        let baseline = LocalCallAudioMetrics.snapshot
        let (app, project, id, backend) = fixture()
        app.allSessionSummaries[0].origin = .legacyRxCode
        app.agentProfiles = [AgentProfile(id: project.id, name: "Echo", instructions: "Repeat just the requested words.", workingDirectory: project.path)]
        let call = DesktopThreadCall()
        let target = try XCTUnwrap(call.target(for: id, app: app))
        let host = PairedVoiceAudioDriver(), phone = PairedVoiceAudioDriver()
        let format = VoicePCMFormat(sampleRate: 24_000, channels: 1)
        let frames = try await phone.start(format: format)
        var hostPeer: PairedVoicePeer?, phonePeer: PairedVoicePeer?
        let connected = expectation(description: "Phone and host connected")
        connected.expectedFulfillmentCount = 2
        hostPeer = try PairedVoicePeer(factory: host.device.makeFactory, relay: nil, signal: { signal in
            Task { do { try await phonePeer?.apply(signal) } catch { XCTFail(error.localizedDescription) } }
        }, changed: { if $0 == .connected { connected.fulfill() } })
        phonePeer = try PairedVoicePeer(factory: phone.device.makeFactory, relay: nil, signal: { signal in
            Task { do { try await hostPeer?.apply(signal) } catch { XCTFail(error.localizedDescription) } }
        }, changed: { if $0 == .connected { connected.fulfill() } })
        defer {
            phone.stop()
            hostPeer?.close()
            phonePeer?.close()
            host.device.shutdown()
            phone.device.shutdown()
        }
        try await hostPeer?.offer(relay: nil)
        await fulfillment(of: [connected], timeout: 15)
        await call.start(target, app: app, audio: host, configuration: PetConfiguration())
        guard call.session?.lifecycle == .active else { return XCTFail(call.failure ?? "Realtime failed to connect.") }
        hostPeer?.setSending(true)
        phonePeer?.setSending(true)
        phone.setCaptureEnabled(true)
        var audibleFrames = 0
        var lastAudible = ContinuousClock.now
        let listen = Task {
            for await frame in frames {
                if frame.data.withUnsafeBytes({ $0.bindMemory(to: Int16.self).contains { abs(Int($0)) > 300 } }) {
                    audibleFrames += 1
                    lastAudible = .now
                }
            }
        }
        defer { listen.cancel() }
        do {
            for (index, phrase) in ["blue bicycle", "green train"].enumerated() {
                let before = audibleFrames
                let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
                defer { try? FileManager.default.removeItem(at: file) }
                let speaker = Process()
                speaker.executableURL = URL(fileURLWithPath: "/usr/bin/say")
                speaker.arguments = ["-o", file.path, "--data-format=LEI16@24000", "-v", "Samantha", "Please repeat " + phrase]
                try speaker.run()
                await Task.detached { speaker.waitUntilExit() }.value
                let speech = try AVAudioFile(forReading: file, commonFormat: .pcmFormatInt16, interleaved: true)
                let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: speech.processingFormat, frameCapacity: AVAudioFrameCount(speech.length)))
                try speech.read(into: buffer)
                let pcm = buffer.audioBufferList.pointee.mBuffers
                let data = Data(bytes: try XCTUnwrap(pcm.mData), count: Int(pcm.mDataByteSize))
                try phone.play(VoiceAudioFrame(data: data, format: format))
                let deadline = ContinuousClock.now.advanced(by: .seconds(35))
                while ContinuousClock.now < deadline {
                    let history = app.stateForSession(id).messages
                    if history.count == 2 * (index + 1), audibleFrames > before,
                       ContinuousClock.now - lastAudible > .milliseconds(900) { break }
                    if let failure = call.failure { throw VoiceError.unavailable(failure) }
                    try await Task.sleep(for: .milliseconds(100))
                }
                let history = app.stateForSession(id).messages
                XCTAssertEqual(history.map(\.role), Array(repeating: [RxCodeCore.Role.user, .assistant], count: index + 1).flatMap { $0 })
                XCTAssertTrue(history.last.map { Self.words($0.content).contains(phrase) } == true, String(describing: history.map(\.content)))
                XCTAssertGreaterThan(audibleFrames, before)
                try await Task.sleep(for: .seconds(1))
            }
        } catch {
            await call.end()
            throw error
        }
        await call.end()
        let requests = await backend.receivedRequests
        XCTAssertTrue(requests.isEmpty)
        XCTAssertEqual(LocalCallAudioMetrics.snapshot, baseline)
    }

    func testTwoLivePetTurnsStayInTheOriginalProjectHistory() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["RXCODE_TEST_MAC_LIVE_PET_CALL"] == "1")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pet-call-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "pet-call-\(UUID())"))
        let store = PetVoiceHistoryStore(directory: root.appendingPathComponent("history"))
        let pet = PetController(defaults: defaults, historyStore: store)
        let app = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let project = RxCodeCore.Project(name: "Original", path: root.path)
        let other = RxCodeCore.Project(name: "Other", path: root.path)
        app.projects = [project, other]
        pet.configuration.voiceMode = .localPipeline
        pet.configuration.customAgent = .init(provider: .codex)
        pet.configuration.pinnedProjectId = project.id
        pet.configuration.speechLocaleIdentifier = "en-US"
        let scope = pet.voiceHistoryScope(in: app)
        let hardware = pet.makeLocalCallAudio(for: .localPipeline)
        let session = try await pet.buildVoiceSession(for: .localPipeline, audio: hardware, appState: app, targetProject: project, scope: scope)
        pet.voiceAppState = app
        pet.voiceSession = session
        do {
            try await session.start()
            try await speak(["Please repeat blue bicycle.", "Please repeat green train."],
                            session: session, hardware: hardware, timeout: .seconds(65)) { index in
                if index == 0 { pet.configuration.pinnedProjectId = other.id }
            }
        } catch {
            await pet.stopVoice(drainAnnouncements: false)
            throw error
        }
        await pet.stopVoice(drainAnnouncements: false)
        let original = try await store.archive(scope: scope)
        let unrelated = try await store.archive(scope: pet.voiceHistoryScope(in: app))
        XCTAssertEqual(original.turns.filter(\.isUser).map { Self.words($0.text) },
                       ["please repeat blue bicycle", "please repeat green train"])
        XCTAssertEqual(original.turns.filter { !$0.isUser }.count, 2)
        XCTAssertTrue(unrelated.turns.isEmpty)
        XCTAssertFalse(hardware.captureEnabled)
    }
    private static func words(_ text: String) -> String {
        text.lowercased().split { !$0.isLetter }.joined(separator: " ")
    }

    private func speak(_ questions: [String], session: VoiceSession, hardware: PetVoiceAudioDriver,
                       timeout: Duration, afterTurn: (Int) -> Void = { _ in }) async throws {
        // Let the input graph and recognizer receive initial room tone.
        try await Task.sleep(for: .seconds(2))
        for (index, question) in questions.enumerated() {
            let previousDuration = hardware.heardDuration
            let speaker = Process()
            speaker.executableURL = URL(fileURLWithPath: "/usr/bin/say")
            var route: [String] = []
            if let device = ProcessInfo.processInfo.environment["RXCODE_TEST_SPEECH_OUTPUT_DEVICE"] {
                route = ["-a", device]
            }
            speaker.arguments = route + ["-v", "Samantha", "-r", "145", "--", question]
            try speaker.run()
            var peakInput: Float = 0
            var peakOutput: Float = 0
            var lastAudible = ContinuousClock.now
            func receivedAudio() -> Bool {
                if hardware.realtimeDevice == nil { return hardware.heardDuration > previousDuration }
                return peakOutput > 0 && ContinuousClock.now - lastAudible > .milliseconds(900)
            }
            let deadline = ContinuousClock.now.advanced(by: timeout)
            while ContinuousClock.now < deadline {
                if case .failed(let error) = session.lifecycle { throw error }
                if session.lifecycle == .stopped { throw VoiceError.unavailable("Call ended before the reply.") }
                peakInput = max(peakInput, session.meters.input)
                peakOutput = max(peakOutput, session.meters.output)
                if session.meters.output > 0.03 { lastAudible = .now }
                if session.transcript.filter({ !$0.isUser && $0.isFinal }).count == index + 1,
                   receivedAudio(), !hardware.hasPendingPlayback { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            let users = session.transcript.filter { $0.isUser && $0.isFinal }.count
            let replies = session.transcript.filter { !$0.isUser && $0.isFinal }.count
            guard !speaker.isRunning, speaker.terminationStatus == 0, users == index + 1, replies == index + 1,
                  receivedAudio(), !hardware.hasPendingPlayback else {
                throw VoiceError.unavailable("Turn \(index + 1): peak input \(peakInput), user turns \(users), replies \(replies), rendered \(hardware.heardDuration - previousDuration), transcript \(session.transcript.map(\.text)).")
            }
            afterTurn(index)
            try await Task.sleep(for: .seconds(1))
        }
    }

}
