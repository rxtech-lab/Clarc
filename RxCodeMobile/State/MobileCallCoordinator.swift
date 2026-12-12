import AVFAudio
import CallKit
import RxCodeChatKit
import RxCodeCore
import Observation
import RxCodeSync
import os
@preconcurrency import WebRTC

@MainActor
protocol MobileConnectionTone {
    func start()
    func playConnected()
    func stop()
}

/// AVAudioPlayer can synchronously activate the audio session during playback.
private actor ConnectionTonePlayer {
    private var player: AVAudioPlayer?

    func play(_ url: URL?, loops: Int, volume: Float) -> Bool {
        guard let url else { return false }
        player = try? AVAudioPlayer(contentsOf: url)
        player?.volume = volume
        player?.numberOfLoops = loops
        return player?.play() == true
    }

    func stop() {
        player?.stop()
        player = nil
    }
}

@MainActor
final class MobileAgentConnectionTone: MobileConnectionTone {
    private let player = ConnectionTonePlayer()
    private var pairingID: UUID?
    private var activation: Task<Void, Error>?

    /// Pairing runs before there is a CallKit audio session.
    func startPairing() {
        stop()
        let id = UUID()
        pairingID = id
        let activation = MobileAudioSession.shared.activate(for: id, category: .playback, mode: .default, options: .mixWithOthers)
        self.activation = activation
        MobileAudioSession.shared.enqueue { [self] in
            let result = await activation.result
            guard pairingID == id else { return }
            if case .success = result, await player.play(AgentConnectionSound.url, loops: -1, volume: 0.25) { return }
            if pairingID == id { stop() }
        }
    }

    func start() {
        play(AgentConnectionSound.url, loops: -1, volume: 0.25)
    }

    func playConnected() {
        play(AgentConnectionSound.connectedURL, loops: 0, volume: 1)
    }

    private func play(_ url: URL?, loops: Int, volume: Float) {
        MobileAudioSession.shared.enqueue { [player] in
            _ = await player.play(url, loops: loops, volume: volume)
        }
    }

    func stop() {
        MobileAudioSession.shared.enqueue { [player] in await player.stop() }
        activation?.cancel()
        activation = nil
        if let pairingID {
            MobileAudioSession.shared.release(pairingID)
            self.pairingID = nil
        }
    }
}

@MainActor @Observable
final class MobileCallCoordinator {
    static let shared: MobileCallCoordinator = {
        #if DEBUG && targetEnvironment(simulator)
        if UITestSupport.isActive && ProcessInfo.processInfo.arguments.contains("-uitest-call-provider") {
            return MobileCallCoordinator(system: SimulatedCallProvider(), audio: SimulatedCallAudio())
        }
        #endif
        return MobileCallCoordinator(system: MobileCallSystem(), audio: MobileWebRTCAudio())
    }()
    private let system: any MobileCallReporting
    private let audio: any MobileCallAudio
    private let tone: any MobileConnectionTone
    private var tonePlaying = false
    private let connectionTimeout: Duration
    private weak var app: MobileAppState?
    private(set) var current: VoiceCallEndpoint?
    private(set) var title = ""
    private(set) var connected = false
    private(set) var muted = false
    var showing = false
    var failure: String?
    private var audioEnableRequests = 0
    private(set) var ioEnabled = false
    private var lastState: VoiceCallState?
    private var peer: PairedVoicePeer?
    private var bufferedCandidates: [VoiceCallMedia.Signal] = []
    private var pendingAnswer: ((Bool) -> Void)?
    private var answerPrepared = false
    private var answerSent = false
    private var reports: [UUID: [(Error?) -> Void]] = [:]
    private var reported: [UUID: Date] = [:]
    private var endsDuringReport: [UUID: VoiceCallEndReason] = [:]
    private var timeout: Task<Void, Never>?
    private var terminal: [UUID: (reason: VoiceCallEndReason, until: Date)] = [:]
    private var pendingEnds: [UUID: (host: String, action: VoiceCallAction)] = [:]
    private var startRequested = false
    private(set) var hasConnected = false
    /// When the call first connected; drives the call screen's duration timer.
    private(set) var connectedAt: Date?
    private(set) var onSpeaker = false
    /// The route to put back when the session is activated or reconfigured during this call.
    private var chosenRoute: MobileCallAudioRoute?
    private var interruption: NSObjectProtocol?
    private var routeChange: NSObjectProtocol?
    private var interruptedCallID: UUID?
    private let transmit: ((Payload, String) async throws -> Void)?
    private let logger = Logger(subsystem: "app.rxlab.rxcodemobile", category: "VoiceCall")
    var localEndpoint: String { app?.localPublicKeyHex ?? "" }

    init(system: any MobileCallReporting, audio: any MobileCallAudio, connectionTimeout: Duration = .seconds(30),
         tone: (any MobileConnectionTone)? = nil,
         transmit: ((Payload, String) async throws -> Void)? = nil) {
        self.tone = tone ?? MobileAgentConnectionTone()
        self.system = system
        self.audio = audio
        self.connectionTimeout = connectionTimeout
        self.transmit = transmit
        system.coordinator = self
        audio.sessionConfigured = { [weak self] in
            guard let self, chosenRoute == .speaker else { return }
            applyChosenRoute()
        }
    }

    func bind(_ app: MobileAppState, notificationCenter: NotificationCenter = .default) {
        self.app = app
        guard interruption == nil else { return }
        interruption = notificationCenter.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            guard let rawType = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }
            let options = AVAudioSession.InterruptionOptions(rawValue: note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
            MainActor.assumeIsolated { self?.handleInterruption(type, options: options) }
        }
        routeChange = notificationCenter.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt).flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
            MainActor.assumeIsolated { self?.handleRouteChange(reason) }
        }
    }

    func selectRoute(_ route: MobileCallAudioRoute) {
        guard let call = current else { return }
        chosenRoute = route
        // CallKit hasn't handed over the session yet, so the route is applied on activation.
        if call.audioActive { applyChosenRoute(reportsFailure: true) } else { refreshSpeaker() }
    }

    private func applyChosenRoute(reportsFailure: Bool = false) {
        guard let id = current?.id, current?.audioActive == true, chosenRoute != nil else { return }
        MobileAudioSession.shared.enqueue { [self] in
            guard current?.id == id, current?.audioActive == true, let route = chosenRoute else { return }
            do { try await audio.apply(route) } catch {
                logger.error("Call \(id, privacy: .public) could not change audio route: \(error.localizedDescription, privacy: .public)")
                guard current?.id == id else { return }
                if chosenRoute == route { chosenRoute = nil }
                if reportsFailure { failure = error.localizedDescription }
            }
            refreshSpeaker()
        }
    }

    private func handleRouteChange(_ reason: AVAudioSession.RouteChangeReason?) {
        guard current?.audioActive == true else { return }
        switch reason {
        // The system call screen, Control Center or an accessory moved the call, so follow it.
        // A category change is WebRTC configuring the session and says nothing about the user's choice.
        case .override, .newDeviceAvailable, .oldDeviceUnavailable:
            chosenRoute = audio.isOnSpeaker ? .speaker : nil
        default: break
        }
        refreshSpeaker()
    }

    private func refreshSpeaker() {
        guard let call = current else { onSpeaker = false; return }
        onSpeaker = call.audioActive ? audio.isOnSpeaker : chosenRoute == .speaker
    }

    private func handleInterruption(_ type: AVAudioSession.InterruptionType, options: AVAudioSession.InterruptionOptions) {
        guard let call = current else { return }
        switch type {
        case .began:
            guard call.audioActive else { return }
            interruptedCallID = call.id
            current?.setAudioActive(false, for: call.id)
        case .ended:
            guard interruptedCallID == call.id else { return }
            interruptedCallID = nil
            guard options.contains(.shouldResume) else { return }
            current?.setAudioActive(true, for: call.id)
        @unknown default:
            return
        }
        updateIO()
    }

    /// `target.title` identifies the conversation to the Mac, which can reject a title it doesn't recognize.
    /// `name` is only what this phone shows, such as the agent's name.
    func dial(_ target: VoiceCallTarget, name: String? = nil, desktop: PairedDesktop) {
        guard current == nil, desktop.voiceCalls?.supports(.phone) == true,
              let app, app.activePairedDesktop?.id == desktop.id else { return }
        MobileVoiceInputSession.interruptForCall()
        let invite = VoiceCallInvitation(origin: .phone, host: desktop.pubkeyHex, endpoints: [localEndpoint],
                                         conversation: target.conversation, title: target.title, expiresAt: Date.now.addingTimeInterval(45),
                                         agentProfileID: target.agentProfileID)
        let name = name ?? target.title
        begin(VoiceCallEndpoint(id: invite.id, host: invite.host, endpoint: localEndpoint, invitation: invite), name: name)
        let action = CXStartCallAction(call: invite.id, handle: CXHandle(type: .generic, value: name))
        action.isVideo = false
        system.request(action) { [weak self] error in
            if let error { self?.fail(id: invite.id, error: error) }
        }
    }

    private func begin(_ invite: VoiceCallInvitation, endpoint: String) {
        begin(VoiceCallEndpoint(id: invite.id, host: invite.host, endpoint: endpoint, invitation: invite), name: invite.title)
    }

    private func begin(_ call: VoiceCallEndpoint, name: String) {
        current = call
        title = name
        failure = nil
        connected = false
        hasConnected = false
        connectedAt = nil
        muted = false
        audioEnableRequests = 0
        chosenRoute = nil
        onSpeaker = false
        showing = true
        armTimeout(call.id)
    }

    private func reportIncoming(_ id: UUID, name: String, completion: @escaping (Error?) -> Void) {
        if reported[id] != nil { completion(nil); return }
        if reports[id] != nil { reports[id]?.append(completion); return }
        reports[id] = [completion]
        system.reportIncoming(id, title: name) { [self] error in
            reported[id] = Date.now.addingTimeInterval(120)
            if let reason = endsDuringReport.removeValue(forKey: id), error == nil { system.ended(id, reason: reason) }
            let callbacks = reports.removeValue(forKey: id) ?? []
            for callback in callbacks { callback(error) }
        }
    }

    func receivePush(_ payload: [AnyHashable: Any], completion: @escaping () -> Void) {
        prune()
        let wireID = (payload["callID"] as? String).flatMap(UUID.init(uuidString:))
        let id = wireID ?? UUID()
        let name = payload["caller"] as? String ?? "RxCode"
        if reports[id] != nil || reported[id] != nil || current?.id == id {
            reportIncoming(id, name: name) { _ in completion() }
            return
        }
        let host = payload["host"] as? String
        let binding = (payload["registrationID"] as? String).flatMap(UUID.init(uuidString:))
        let desktop = app?.pairedDesktops.first { $0.pubkeyHex == host && binding != nil && $0.voipRegistrationID == binding }
        let expiry = Date(timeIntervalSince1970: (payload["expiresAt"] as? NSNumber)?.doubleValue ?? 0)
        let reason: VoiceCallEndReason?
        if let ended = terminal[id] { reason = ended.reason }
        else if wireID == nil || desktop == nil { reason = .unpaired }
        else if expiry <= .now || expiry.timeIntervalSinceNow > VoiceCallLedger.maximumInviteLifetime { reason = .expired }
        else if current != nil { reason = .busy }
        else { reason = nil }
        if let reason {
            terminal[id] = (reason, Date.now.addingTimeInterval(120))
            reportIncoming(id, name: name) { [weak self] error in
                if error == nil { self?.system.ended(id, reason: reason) }
                completion()
            }
            if reason == .busy, let desktop {
                Task { try? await send(.voiceCall(.action(id: id, action: .decline)), to: desktop.pubkeyHex) }
            }
            return
        }
        guard let desktop, let app else {
            reportIncoming(id, name: name) { [weak self] error in
                if error == nil { self?.system.ended(id, reason: .failed) }
                completion()
            }
            return
        }
        begin(VoiceCallEndpoint(id: id, host: desktop.pubkeyHex, endpoint: localEndpoint), name: name)
        reportIncoming(id, name: name) { [weak self] error in
            if let error { self?.fail(id: id, error: error) }
            completion()
        }
        Task { await app.wakeForVoiceCall(from: desktop, id: id) }
    }

    func performStart(_ id: UUID, completion: @escaping (Bool) -> Void) {
        guard let invite = current?.invitation, invite.id == id, invite.origin == .phone, !startRequested else { completion(false); return }
        startRequested = true
        Task {
            var completed = false
            do {
                guard await audio.permission() else { throw CallError.permission }
                await MobileAudioSession.shared.waitForPendingChanges()
                guard current?.id == id else { completion(false); return }
                try audio.prepare()
                system.connecting(id, title: title)
                completed = true
                completion(true)
                try await send(.voiceCall(.dial(invite)), to: invite.host)
            } catch {
                if !completed { completion(false) }
                fail(id: id, error: error)
            }
        }
    }

    func performAnswer(_ id: UUID, completion: @escaping (Bool) -> Void) {
        guard let call = current, call.id == id, call.invitation?.origin != .phone,
              call.phase == .ringing, pendingAnswer == nil else { completion(false); return }
        pendingAnswer = completion
        MobileVoiceInputSession.interruptForCall()
        Task {
            do {
                guard await audio.permission() else { throw CallError.permission }
                await MobileAudioSession.shared.waitForPendingChanges()
                guard current?.id == id, pendingAnswer != nil else { return }
                try audio.prepare()
                answerPrepared = true
                sendPreparedAnswer()
            } catch { fail(id: id, error: error) }
        }
    }

    private func sendPreparedAnswer() {
        guard let call = current, call.invitation?.origin == .agent, call.phase == .ringing,
              call.hostConfirmed, answerPrepared, !answerSent, pendingAnswer != nil else { return }
        answerSent = true
        Task {
            guard current?.id == call.id, pendingAnswer != nil else { return }
            do { try await send(.voiceCall(.action(id: call.id, action: .answer)), to: call.host) }
            catch { if current?.id == call.id { answerSent = false; lostConnection(); reconcile() } }
        }
    }

    func receive(_ control: VoiceCallControl, from host: String) {
        guard let app, app.pairedDesktops.contains(where: { $0.pubkeyHex == host }) else { return }
        if case .state(let state) = control {
            let invite = state.invitation
            guard invite.host == host, invite.endpoints.contains(localEndpoint) else { return }
            if case .ended(let reason) = state.phase(for: localEndpoint) {
                if pendingEnds[invite.id]?.host == host { pendingEnds.removeValue(forKey: invite.id) }
                if current?.id != invite.id {
                    terminal[invite.id] = (reason, max(.now, invite.expiresAt).addingTimeInterval(120))
                    return
                }
            }
            prune()
            if current == nil, terminal[invite.id] == nil, invite.origin == .agent, invite.host == host,
               invite.endpoints.contains(localEndpoint), invite.expiresAt > .now, state.phase(for: localEndpoint) == .ringing,
               app.pairedDesktops.contains(where: { $0.pubkeyHex == host && $0.voiceCalls?.supports(.agent) == true }) {
                begin(invite, endpoint: localEndpoint)
                reportIncoming(invite.id, name: invite.title) { [weak self] error in
                    if let error { self?.fail(id: invite.id, error: error) }
                }
            }
        }
        guard current?.receive(control, from: host) == true, let call = current else { return }
        if case .state(let state) = control { lastState = state }
        if let invite = call.invitation, invite.origin == .agent { title = invite.title }
        switch call.phase {
        case .ringing: sendPreparedAnswer()
        case .ended(let reason):
            if reason == .busy { failure = String(localized: "Another call is already in progress on your Mac.") }
            if reason == .failed { failure = CallError.connection.localizedDescription }
            finish(call.id, reason: reason)
        case .accepted:
            if call.hostConfirmed, peer == nil { sendSignal(.ready, call: call) }
            applyConnectionState()
        }
    }

    func receive(_ media: VoiceCallMedia, from host: String) {
        guard let call = current, let state = lastState, media.matches(state, sender: host, local: call.endpoint),
              call.id == media.id else { return }
        do {
            switch media.signal {
            case .candidate where peer == nil:
                if bufferedCandidates.count < 256 { bufferedCandidates.append(media.signal) }
                return
            case .offer(_, _, let relay) where peer == nil:
                peer = try PairedVoicePeer(factory: RTCPeerConnectionFactory(), relay: relay, signal: { [weak self] in
                    self?.sendSignal($0, call: call)
                }, changed: { [weak self] state in
                    guard let self, current?.id == call.id else { return }
                    switch state {
                    case .connected: mediaConnected(call.id)
                    case .disconnected: mediaDisconnected(call.id)
                    case .failed, .closed: fail(id: call.id, error: CallError.connection)
                    default: break
                    }
                })
            case .answer, .ready: return
            default: break
            }
            guard let peer else { return }
            let signals = [media.signal] + bufferedCandidates
            bufferedCandidates.removeAll()
            Task { [weak self] in
                do {
                    for signal in signals {
                        guard self?.current?.id == call.id else { return }
                        try await peer.apply(signal)
                    }
                } catch { self?.fail(id: call.id, error: error) }
            }
        } catch { fail(id: call.id, error: error) }
    }

    func mediaConnected(_ id: UUID) {
        guard let call = current, call.id == id, call.phase == .accepted(endpoint: call.endpoint) else { return }
        connected = true
        applyConnectionState()
    }

    func mediaDisconnected(_ id: UUID) {
        guard current?.id == id else { return }
        connected = false
        updateIO()
        armTimeout(id)
    }

    private func applyConnectionState() {
        if let call = current, call.hostConfirmed, connected, call.phase == .accepted(endpoint: call.endpoint) {
            timeout?.cancel()
            timeout = nil
            if !hasConnected {
                hasConnected = true
                connectedAt = Date()
                if call.invitation?.origin == .phone { system.connected(call.id) }
            }
            // An incoming answer must complete before CallKit activates the microphone.
            let answer = pendingAnswer
            pendingAnswer = nil
            answer?(true)
        }
        updateIO()
    }

    func activated(_ active: Bool, id: UUID) {
        guard current?.id == id else { return }
        // A CallKit transition supersedes any pending interruption resume.
        interruptedCallID = nil
        current?.setAudioActive(active, for: id)
        if active { applyChosenRoute() }
        refreshSpeaker()
        updateIO()
    }

    private var isThreadCall: Bool {
        if case .thread = current?.invitation?.conversation { return true }
        return false
    }

    private func updateIO() {
        let shouldPlay = current?.audioActive == true && !hasConnected
            && current?.invitation?.origin == .phone
        if shouldPlay != tonePlaying {
            tonePlaying = shouldPlay
            if shouldPlay { tone.start() } else { tone.stop() }
        }
        let enable = current?.captureAllowed == true && connected
        if ioEnabled && !enable && isThreadCall {
            tone.stop()
        }
        peer?.setSending(enable && !muted)
        if enable != ioEnabled {
            ioEnabled = enable
            audio.enable(enable)
            if enable {
                if audioEnableRequests == 0 && isThreadCall { tone.playConnected() }
                audioEnableRequests += 1
            }
            if let id = current?.id {
                logger.info("Call \(id, privacy: .public) requested device I/O \(enable)")
            }
        }
    }

    func requestMute() {
        guard let call = current else { return }
        system.request(CXSetMutedCallAction(call: call.id, muted: !muted)) { [weak self] error in
            if let error, self?.current?.id == call.id { self?.failure = error.localizedDescription }
        }
    }
    func setMuted(_ value: Bool, for id: UUID) -> Bool {
        guard current?.id == id else { return false }
        muted = value
        updateIO()
        return true
    }
    func requestEnd() {
        guard let id = current?.id else { return }
        system.request(CXEndCallAction(call: id)) { [weak self] error in if error != nil { self?.performEnd(id) } }
    }
    func performEnd(_ id: UUID) {
        guard let call = current, call.id == id else { return }
        let declined = call.invitation?.origin != .phone && call.phase == .ringing && pendingAnswer == nil
        tellHost(call, action: declined ? .decline : .end)
        finish(id, reason: declined ? .declined : .hungUp)
    }
    func reset() { if let call = current { tellHost(call, action: .end); finish(call.id, reason: .failed) } }
    func timedOut(_ id: UUID) { fail(id: id, error: CallError.connection) }
    func unpair(_ host: String) { if let call = current, call.host == host { finish(call.id, reason: .unpaired) } }

    func reconcile() {
        prune()
        if let call = current {
            let echoesID = app?.pairedDesktops.contains {
                $0.pubkeyHex == call.host && $0.voiceCalls?.echoesReconciliationID == true
            } == true
            let request = current?.requestReconciliation(expectsEcho: echoesID)
            Task { try? await send(.voiceCall(.action(id: call.id, action: .reconcile, reconciliationID: request)), to: call.host) }
            if call.hostConfirmed, call.phase == .accepted(endpoint: call.endpoint), peer == nil { sendSignal(.ready, call: call) }
        }
        for (id, end) in pendingEnds { Task { try? await send(.voiceCall(.action(id: id, action: end.action)), to: end.host) } }
    }
    func lostConnection() {
        guard let id = current?.id else { return }
        current?.lostConnection()
        answerSent = false
        updateIO()
        armTimeout(id)
    }

    func hostReachable(_ host: String) {
        if let call = current, call.host == host, call.needsReconciliationRequest { reconcile() }
    }

    private func armTimeout(_ id: UUID) {
        guard timeout == nil else { return }
        timeout = Task { [weak self, connectionTimeout] in
            try? await Task.sleep(for: connectionTimeout)
            if !Task.isCancelled { self?.timedOut(id) }
        }
    }
    private func fail(id: UUID, error: Error) {
        guard let call = current, call.id == id else { return }
        failure = error.localizedDescription
        tellHost(call, action: .end)
        finish(id, reason: .failed)
    }
    private func finish(_ id: UUID, reason: VoiceCallEndReason) {
        guard current?.id == id else { return }
        interruptedCallID = nil
        current?.end(reason)
        updateIO()
        terminal[id] = (reason, Date.now.addingTimeInterval(120))
        let answer = pendingAnswer
        pendingAnswer = nil
        answerPrepared = false
        answerSent = false
        answer?(false)
        timeout?.cancel()
        timeout = nil
        if reports[id] != nil { endsDuringReport[id] = reason }
        else { system.ended(id, reason: reason) }
        peer?.close()
        peer = nil
        bufferedCandidates.removeAll()
        lastState = nil
        current = nil
        chosenRoute = nil
        onSpeaker = false
        connected = false
        startRequested = false
        showing = false
        logger.info("Ended call \(id, privacy: .public) reason \(reason.rawValue, privacy: .public), audio enable requests \(self.audioEnableRequests)")
    }
    private func prune() {
        terminal = terminal.filter { $0.value.until > .now }
        reported = reported.filter { $0.value > .now || current?.id == $0.key }
        pendingEnds = pendingEnds.filter { terminal[$0.key] != nil }
    }
    private func tellHost(_ call: VoiceCallEndpoint, action: VoiceCallAction) {
        pendingEnds[call.id] = (call.host, action)
        Task { try? await send(.voiceCall(.action(id: call.id, action: action)), to: call.host) }
    }
    private func sendSignal(_ signal: VoiceCallMedia.Signal, call: VoiceCallEndpoint) {
        Task {
            guard current?.id == call.id else { return }
            do { try await send(.voiceCallMedia(.init(id: call.id, host: call.host, endpoint: call.endpoint, signal: signal)), to: call.host) }
            catch { fail(id: call.id, error: error) }
        }
    }
    private func send(_ payload: Payload, to host: String) async throws {
        if let transmit { try await transmit(payload, host); return }
        guard let app, app.pairedDesktops.contains(where: { $0.pubkeyHex == host }) else { throw CallError.connection }
        try await app.client.send(payload, toHex: host)
    }
    private enum CallError: LocalizedError {
        case permission, connection
        var errorDescription: String? {
            switch self {
            case .permission: "Allow microphone access in Settings to make a voice call."
            case .connection: "The call could not connect to your Mac."
            }
        }
    }
}
