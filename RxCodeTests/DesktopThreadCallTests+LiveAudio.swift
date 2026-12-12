import AppKit
import AVFoundation
import RxAgentCore
import RxAgentVoice
import RxCodeCore
import RxCodeSync
import XCTest
@testable import RxCode

extension DesktopThreadCallTests {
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
            await backend.enqueueScript([.systemInit(sessionId: "voice-session"), .assistantText(reply), .result(sessionId: "voice-session")],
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
        XCTAssertTrue(app.stateForSession(id).messages.isEmpty)
        await call.end()
        XCTAssertFalse(hardware.captureEnabled)
        XCTAssertEqual(LocalCallAudioMetrics.snapshot[.connectedCue, default: 0], sounds[.connectedCue, default: 0] + 1)
        XCTAssertGreaterThan(LocalCallAudioMetrics.snapshot[.ringbackStarted, default: 0], sounds[.ringbackStarted, default: 0])
        XCTAssertGreaterThan(LocalCallAudioMetrics.snapshot[.ringbackStopped, default: 0], sounds[.ringbackStopped, default: 0])
        let requests = await backend.receivedRequests
        if liveID == nil { XCTAssertEqual(requests.map(\.sessionId), [nil, "voice-session"]) }
    }

    func testAgentVoiceSelectionAndRealtimeHistory() async throws {
        let (app, project, id, backend) = fixture()
        let profile = AgentProfile(id: project.id, name: "Harbor", instructions: "Use short sentences.", workingDirectory: project.path)
        app.agentProfiles = [profile]
        app.updateState(id) { $0.messages = [ChatMessage(role: .user, content: "Remember the blue bicycle.")] }
        let launch = try await app.prepareAgentVoiceLaunch(projectID: project.id, thread: id, agent: profile, transport: .websocket)
        XCTAssertTrue(launch.realtimeContext.contains("Harbor"))
        XCTAssertTrue(launch.realtimeContext.contains(profile.instructions))
        XCTAssertTrue(launch.realtimeContext.contains("delegate the request"))
        XCTAssertTrue(launch.threadInstructions?.contains("ide__agent_schedule with action=create") == true)
        XCTAssertTrue(launch.threadInstructions?.contains("kind=note") == true)
        XCTAssertTrue(launch.configOverrides.contains("mcp_servers.rxcode-ide.required=true"))
        XCTAssertTrue(launch.isReadOnly)
        let bridge = IDEMCPServer.bridgeCommand(forPort: try XCTUnwrap(launch.idePort))
        try await checkAgentVoiceTools(app: app, agentID: profile.id, command: bridge.command, args: bridge.args)
        XCTAssertEqual(launch.recentConversation.map(\.text), ["Remember the blue bicycle."])
        XCTAssertEqual(app.stateForSession(id).messages.map(\.content), ["Remember the blue bicycle."])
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
        let replies = session.transcript.filter { !$0.isUser && $0.isFinal }.map { Self.words($0.text) }
        await call.end()
        XCTAssertTrue(app.stateForSession(id).messages.isEmpty)
        XCTAssertEqual(replies.count, 2)
        XCTAssertTrue(replies.first?.contains("blue bicycle") == true, String(describing: replies))
        XCTAssertTrue(replies.last?.contains("green train") == true, String(describing: replies))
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
                    let replies = call.session?.transcript.filter { !$0.isUser && $0.isFinal }
                    if replies?.count == index + 1, audibleFrames > before,
                       ContinuousClock.now - lastAudible > .milliseconds(900) { break }
                    if let failure = call.failure { throw VoiceError.unavailable(failure) }
                    try await Task.sleep(for: .milliseconds(100))
                }
                let replies = call.session?.transcript.filter { !$0.isUser && $0.isFinal }.map(\.text) ?? []
                XCTAssertEqual(replies.count, index + 1)
                XCTAssertTrue(replies.last.map { Self.words($0).contains(phrase) } == true, String(describing: replies))
                XCTAssertTrue(app.stateForSession(id).messages.isEmpty)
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
