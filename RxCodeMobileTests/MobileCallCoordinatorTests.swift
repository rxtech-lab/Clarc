import AVFAudio
import CallKit
import RxCodeCore
import UIKit
import RxCodeSync
import SwiftUI
import XCTest
@testable import RxCodeMobile

@MainActor
final class MobileCallCoordinatorTests: XCTestCase {
    private final class System: MobileCallReporting {
        weak var coordinator: MobileCallCoordinator?
        var calls: [UUID] = []
        var ends: [UUID] = []
        var outgoingStarts: [UUID] = []
        var connectedCalls: [UUID] = []
        var delayReport = false
        var completeReport: ((Error?) -> Void)?
        func request(_ action: CXCallAction, completion: @escaping (Error?) -> Void) {
            if action is CXStartCallAction { outgoingStarts.append(action.callUUID) }
            completion(nil)
        }
        func reportIncoming(_ id: UUID, title: String, completion: @escaping (Error?) -> Void) {
            calls.append(id)
            if delayReport { completeReport = completion } else { completion(nil) }
        }
        func connecting(_ id: UUID, title: String) {}
        func connected(_ id: UUID) { connectedCalls.append(id) }
        func ended(_ id: UUID, reason: VoiceCallEndReason) { ends.append(id) }
    }
    private final class Audio: MobileCallAudio {
        var changes: [Bool] = []
        var checkPermission: () async -> Bool = { true }
        var enabling: (() -> Void)?
        var preparations = 0
        var sessionConfigured: (() -> Void)?
        var isOnSpeaker = false
        var routes: [MobileCallAudioRoute] = []
        func apply(_ route: MobileCallAudioRoute) async throws { routes.append(route); isOnSpeaker = route == .speaker }
        func permission() async -> Bool { await checkPermission() }
        func prepare() throws { preparations += 1 }
        func enable(_ active: Bool) { if active { enabling?() }; changes.append(active) }
    }

    private final class Tone: MobileConnectionTone {
        var changes: [Bool] = []
        var connectedCount = 0
        func playConnected() { connectedCount += 1 }
        func start() { changes.append(true) }
        func stop() { changes.append(false) }
    }

    private func outgoingCall(notificationCenter: NotificationCenter = .default, tone: Tone? = nil, conversation: VoiceCallConversation = .pet(scope: "workspace"),
                              transmit: @escaping (Payload, String) async throws -> Void) throws
        -> (MobileAppState, MobileCallCoordinator, System, Audio, VoiceCallInvitation) {
        let app = MobileAppState()
        let desktop = PairedDesktop(pubkeyHex: "host", voiceCalls: .init(outgoing: true, incoming: false),
                                    displayName: "Mac", pairedAt: .now)
        app.pairedDesktops = [desktop]
        app.pairedDesktopPubkey = desktop.pubkeyHex
        let system = System(), audio = Audio()
        let phone = MobileCallCoordinator(system: system, audio: audio, tone: tone, transmit: transmit)
        phone.bind(app, notificationCenter: notificationCenter)
        phone.dial(.init(conversation: conversation, title: "Test"), desktop: desktop)
        let invite = try XCTUnwrap(phone.current?.invitation)
        XCTAssertEqual(system.outgoingStarts, [invite.id])
        return (app, phone, system, audio, invite)
    }

    func testPicturesUseTheCurrentBytesAndMac() throws {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 12, height: 12))
        let profile = AgentProfile(name: "Same name")
        func agent(_ color: UIColor) -> AgentHubAgent {
            let data = renderer.pngData { context in
                color.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 12, height: 12))
            }
            return AgentHubAgent(profile: profile, modelLabel: "", avatarPNG: data)
        }
        let red = agent(.red)
        let image = try XCTUnwrap(MobileAgentPictures.image(red, host: "one"))
        XCTAssertTrue(MobileAgentPictures.image(red, host: "one") === image)
        XCTAssertFalse(MobileAgentPictures.image(red, host: "two") === image)
        let blue = try XCTUnwrap(MobileAgentPictures.image(agent(.blue), host: "one"))
        XCTAssertFalse(blue === image)
        for data in [nil, Data([1, 2, 3])] as [Data?] {
            XCTAssertNil(MobileAgentPictures.image(.init(profile: profile, modelLabel: "", avatarPNG: data), host: "one"))
        }
    }

    func testConnectedChimeIsBundledAndCanPlayOnce() throws {
        let player = try AVAudioPlayer(contentsOf: XCTUnwrap(AgentConnectionSound.connectedURL))
        XCTAssertEqual(player.duration, 0.33, accuracy: 0.01)
        XCTAssertEqual(player.numberOfLoops, 0)
    }

    func testAudioResumesAfterInterruptionOnlyWhileCallKitStillOwnsTheSession() throws {
        let notifications = NotificationCenter()
        let (app, phone, _, audio, invite) = try outgoingCall(notificationCenter: notifications) { _, _ in }
        var ledger = VoiceCallLedger()
        _ = ledger.invite(invite)
        let accepted = try XCTUnwrap(ledger.apply(.answer, id: invite.id, from: app.localPublicKeyHex))
        phone.receive(.state(accepted), from: invite.host)
        phone.mediaConnected(invite.id)
        phone.activated(true, id: invite.id)

        func post(_ type: AVAudioSession.InterruptionType, options: AVAudioSession.InterruptionOptions = []) {
            notifications.post(name: AVAudioSession.interruptionNotification, object: nil, userInfo: [
                AVAudioSessionInterruptionTypeKey: type.rawValue,
                AVAudioSessionInterruptionOptionKey: options.rawValue,
            ])
        }
        post(.began)
        post(.ended, options: .shouldResume)
        XCTAssertEqual(audio.changes, [true, false, true])
        post(.began)
        post(.ended)
        XCTAssertFalse(phone.ioEnabled)
        phone.activated(true, id: invite.id)
        post(.began)
        phone.activated(false, id: invite.id)
        post(.ended, options: .shouldResume)
        XCTAssertFalse(phone.ioEnabled)
        phone.performEnd(invite.id)
    }

    func testSpeakerChoiceSurvivesSessionSetupAndFollowsTheSystemCallScreen() async throws {
        let notifications = NotificationCenter()
        let (app, phone, _, audio, invite) = try outgoingCall(notificationCenter: notifications, tone: Tone()) { _, _ in }
        func routeChanged(_ reason: AVAudioSession.RouteChangeReason, onSpeaker: Bool) {
            audio.isOnSpeaker = onSpeaker
            notifications.post(name: AVAudioSession.routeChangeNotification, object: nil,
                               userInfo: [AVAudioSessionRouteChangeReasonKey: reason.rawValue])
        }

        // Chosen while connecting, before CallKit activates the session.
        phone.selectRoute(.speaker)
        XCTAssertTrue(phone.onSpeaker)
        await MobileAudioSession.shared.waitForPendingChanges()
        XCTAssertTrue(audio.routes.isEmpty)
        phone.activated(true, id: invite.id)
        await MobileAudioSession.shared.waitForPendingChanges()
        XCTAssertEqual(audio.routes, [.speaker])
        XCTAssertTrue(phone.onSpeaker)

        // WebRTC sets the category when the call connects, which drops the override.
        routeChanged(.categoryChange, onSpeaker: false)
        audio.sessionConfigured?()
        await MobileAudioSession.shared.waitForPendingChanges()
        XCTAssertEqual(audio.routes, [.speaker, .speaker])
        XCTAssertTrue(phone.onSpeaker)

        // Turning the speaker off on the system call screen sticks.
        routeChanged(.override, onSpeaker: false)
        audio.sessionConfigured?()
        await MobileAudioSession.shared.waitForPendingChanges()
        XCTAssertEqual(audio.routes.count, 2)
        XCTAssertFalse(phone.onSpeaker)

        // So does turning it on there.
        routeChanged(.override, onSpeaker: true)
        XCTAssertTrue(phone.onSpeaker)
        routeChanged(.categoryChange, onSpeaker: false)
        audio.sessionConfigured?()
        await MobileAudioSession.shared.waitForPendingChanges()
        XCTAssertEqual(audio.routes.count, 3)
        XCTAssertTrue(phone.onSpeaker)

        // The next call starts on the default route.
        phone.performEnd(invite.id)
        XCTAssertFalse(phone.onSpeaker)
        audio.sessionConfigured?()
        await MobileAudioSession.shared.waitForPendingChanges()
        XCTAssertEqual(audio.routes.count, 3)
        withExtendedLifetime(app) {}
    }

    func testThreadTonePausesAndStopsBeforeTransmission() throws {
        let tone = Tone()
        let target = VoiceCallConversation.thread(projectID: UUID(), sessionID: "t", provider: .codex)
        let (app, phone, _, audio, invite) = try outgoingCall(tone: tone, conversation: target) { _, _ in }
        audio.enabling = { XCTAssertEqual(tone.changes.last, false) }
        phone.activated(true, id: invite.id)
        phone.showing = false
        phone.showing = true
        phone.activated(true, id: invite.id)
        phone.activated(false, id: invite.id)
        phone.activated(true, id: UUID())
        phone.activated(true, id: invite.id)
        XCTAssertEqual(tone.changes, [true, false, true])
        var ledger = VoiceCallLedger()
        _ = ledger.invite(invite)
        let accepted = try XCTUnwrap(ledger.apply(.answer, id: invite.id, from: app.localPublicKeyHex))
        phone.receive(.state(accepted), from: invite.host)
        phone.mediaConnected(invite.id)
        XCTAssertEqual(tone.connectedCount, 1)
        phone.mediaDisconnected(invite.id)
        phone.activated(true, id: invite.id)
        phone.mediaConnected(invite.id)
        phone.performEnd(invite.id)
        XCTAssertEqual(tone.connectedCount, 1)
        XCTAssertEqual(tone.changes.filter { $0 }.count, 2)
        let desktop = try XCTUnwrap(app.activePairedDesktop)
        phone.dial(.init(conversation: target, title: "Again"), desktop: desktop)
        phone.activated(true, id: invite.id)
        phone.activated(true, id: try XCTUnwrap(phone.current?.id))
        XCTAssertEqual(tone.changes.filter { $0 }.count, 3)
        XCTAssertEqual(tone.connectedCount, 1)
        phone.reset()
        XCTAssertEqual(tone.changes.last, false)
    }

    func testTerminalCallsReleaseToneAndIgnoreLateAudio() throws {
        for reason in [VoiceCallEndReason.cancelled, .declined, .expired, .failed] {
            let tone = Tone()
            let (app, phone, _, _, invite) = try outgoingCall(tone: tone, conversation:
                .thread(projectID: UUID(), sessionID: "t", provider: .codex)) { _, _ in }
            phone.activated(true, id: invite.id)
            switch reason {
            case .expired: phone.timedOut(invite.id)
            case .cancelled: phone.performEnd(invite.id)
            default: phone.receive(.unavailable(id: invite.id, reason: reason), from: invite.host)
            }
            phone.activated(true, id: invite.id)
            XCTAssertEqual(tone.changes, [true, false])
            XCTAssertEqual(tone.connectedCount, 0)
            withExtendedLifetime(app) {}
        }
    }

    func testFirstPairingKeepsRelayUntilCancelledInBackground() async throws {
        let app = MobileAppState()
        app.pairedDesktops = []
        app.clientStarted = true
        let sound = try XCTUnwrap(AgentConnectionSound.url)
        XCTAssertGreaterThan(try AVAudioPlayer(contentsOf: sound).duration, 0)
        app.pairingStatus = .inProgress
        app.handleScenePhase(.background)
        XCTAssertFalse(app.relaySuspendedForBackground)
        await MobileAudioSession.shared.waitForPendingChanges()
        XCTAssertEqual(AVAudioSession.sharedInstance().category, .playback)
        app.cancelPairing()
        XCTAssertTrue(app.relaySuspendedForBackground)
        await app.lifecycleTask?.value
    }

    func testIncomingThreadWaitsForConnectionAndPetHasNoAgentCue() throws {
        let tone = Tone()
        let (app, phone, _, _, outgoing) = try outgoingCall(tone: tone) { _, _ in }
        phone.activated(true, id: outgoing.id)
        XCTAssertEqual(tone.changes, [true])
        var petLedger = VoiceCallLedger()
        _ = petLedger.invite(outgoing)
        phone.receive(.state(try XCTUnwrap(petLedger.apply(.answer, id: outgoing.id, from: app.localPublicKeyHex))), from: outgoing.host)
        phone.mediaConnected(outgoing.id)
        XCTAssertEqual(tone.changes, [true, false])
        XCTAssertEqual(tone.connectedCount, 0)
        phone.performEnd(outgoing.id)
        let incomingTone = Tone()
        let (other, incoming, _, _, _, _) = try setupCall(pushFirst: true, tone: incomingTone)
        let invite = VoiceCallInvitation(origin: .agent, host: "host", endpoints: [other.localPublicKeyHex],
            conversation: .thread(projectID: UUID(), sessionID: "t", provider: .codex), title: "Agent", expiresAt: .now.addingTimeInterval(30))
        var ledger = VoiceCallLedger()
        incoming.receive(.state(try XCTUnwrap(ledger.invite(invite))), from: invite.host)
        incoming.activated(true, id: invite.id)
        XCTAssertTrue(incomingTone.changes.isEmpty)
        XCTAssertEqual(incomingTone.connectedCount, 0)
        incoming.receive(.state(try XCTUnwrap(ledger.apply(.answer, id: invite.id, from: other.localPublicKeyHex))), from: invite.host)
        incoming.mediaConnected(invite.id)
        XCTAssertEqual(incomingTone.connectedCount, 1)
        incoming.reset()
        withExtendedLifetime(app) {}
    }

    func testFirstUsableAudioPlaysChimeAfterMediaReconnects() throws {
        let tone = Tone()
        let (app, phone, _, _, invite) = try outgoingCall(tone: tone, conversation:
            .thread(projectID: UUID(), sessionID: "t", provider: .codex)) { _, _ in }
        var ledger = VoiceCallLedger()
        _ = ledger.invite(invite)
        phone.receive(.state(try XCTUnwrap(ledger.apply(.answer, id: invite.id, from: app.localPublicKeyHex))), from: invite.host)
        phone.mediaConnected(invite.id)
        XCTAssertEqual(tone.connectedCount, 0)
        phone.mediaDisconnected(invite.id)
        phone.activated(true, id: invite.id)
        XCTAssertEqual(tone.connectedCount, 0)
        phone.mediaConnected(invite.id)
        XCTAssertTrue(tone.changes.isEmpty)
        XCTAssertEqual(tone.connectedCount, 1)
        phone.performEnd(invite.id)
    }

    func testAgentNameIsShownWhileTheMacReceivesTheThreadTitle() throws {
        let (app, phone, _, _, first) = try outgoingCall { _, _ in }
        phone.performEnd(first.id)
        let target = VoiceCallTarget(conversation: .thread(projectID: UUID(), sessionID: "t", provider: .codex), title: "Hello")
        phone.dial(target, name: "Bello", desktop: try XCTUnwrap(app.activePairedDesktop))
        let invite = try XCTUnwrap(phone.current?.invitation)
        XCTAssertEqual(invite.title, "Hello")
        XCTAssertEqual(phone.title, "Bello")
        var ledger = VoiceCallLedger()
        _ = ledger.invite(invite)
        phone.receive(.state(try XCTUnwrap(ledger.apply(.answer, id: invite.id, from: app.localPublicKeyHex))), from: invite.host)
        XCTAssertEqual(phone.title, "Bello")
        phone.performEnd(invite.id)
    }

    func testDuplicateOutgoingStartDuringPermissionPromptOnlyDialsOnce() async throws {
        var dials: [VoiceCallInvitation] = []
        let sent = expectation(description: "Phone sends a single dial")
        let (app, phone, system, audio, invite) = try outgoingCall { payload, _ in
            if case .voiceCall(.dial(let invitation)) = payload { dials.append(invitation); sent.fulfill() }
        }
        let prompted = expectation(description: "Waiting for microphone permission")
        var permission: CheckedContinuation<Bool, Never>?
        audio.checkPermission = { await withCheckedContinuation { permission = $0; prompted.fulfill() } }
        var starts: [Bool] = []
        phone.performStart(invite.id) { starts.append($0) }
        await fulfillment(of: [prompted], timeout: 2)
        phone.performStart(invite.id) { starts.append($0) }
        XCTAssertEqual(starts, [false])
        phone.activated(true, id: invite.id)
        XCTAssertTrue(audio.changes.isEmpty)
        permission?.resume(returning: true)
        await fulfillment(of: [sent], timeout: 2)
        XCTAssertEqual(dials, [invite])
        XCTAssertEqual(starts, [false, true])
        XCTAssertEqual(audio.preparations, 1)

        var ledger = VoiceCallLedger()
        _ = ledger.invite(invite)
        let accepted = try XCTUnwrap(ledger.apply(.answer, id: invite.id, from: app.localPublicKeyHex))
        phone.receive(.state(accepted), from: invite.host)
        XCTAssertTrue(audio.changes.isEmpty)
        phone.mediaConnected(invite.id)
        phone.mediaConnected(invite.id)
        XCTAssertEqual(system.connectedCalls, [invite.id])
        XCTAssertEqual(audio.changes, [true])
        phone.performEnd(invite.id)
        phone.activated(true, id: invite.id)
        XCTAssertEqual(audio.changes, [true, false])
        XCTAssertEqual(system.ends, [invite.id])
    }

    func testEndingOutgoingCallDuringPermissionPromptPreventsDial() async throws {
        var dials = 0
        let (app, phone, system, audio, invite) = try outgoingCall { payload, _ in
            if case .voiceCall(.dial) = payload { dials += 1 }
        }
        defer { withExtendedLifetime(app) {} }
        let prompted = expectation(description: "Waiting for microphone permission")
        var permission: CheckedContinuation<Bool, Never>?
        audio.checkPermission = { await withCheckedContinuation { permission = $0; prompted.fulfill() } }
        let failed = expectation(description: "Ended CallKit start fails")
        phone.performStart(invite.id) { ok in XCTAssertFalse(ok); failed.fulfill() }
        await fulfillment(of: [prompted], timeout: 2)
        phone.performEnd(invite.id)
        permission?.resume(returning: true)
        await fulfillment(of: [failed], timeout: 2)
        phone.activated(true, id: invite.id)
        XCTAssertEqual(system.ends, [invite.id])
        XCTAssertEqual(dials, 0)
        XCTAssertEqual(audio.preparations, 0)
        XCTAssertTrue(audio.changes.isEmpty)
    }
    private func setupCall(pushFirst: Bool = false, tone: Tone? = nil, connectionTimeout: Duration = .seconds(30), transmit: @escaping (Payload, String) async throws -> Void = { _, _ in }) throws
        -> (MobileAppState, MobileCallCoordinator, System, Audio, VoiceCallInvitation, VoiceCallLedger) {
        let app = MobileAppState()
        let system = System(), audio = Audio()
        let phone = MobileCallCoordinator(system: system, audio: audio, connectionTimeout: connectionTimeout, tone: tone, transmit: transmit)
        phone.bind(app)
        app.pairedDesktops = [PairedDesktop(pubkeyHex: "host", voiceCalls: .init(outgoing: true, incoming: true, echoesReconciliationID: true),
                                            voipRegistrationID: UUID(), voipRegistered: true,
                                            displayName: "Mac", pairedAt: .now)]
        let invite = VoiceCallInvitation(origin: .agent, host: "host", endpoints: [app.localPublicKeyHex],
                                         conversation: .pet(scope: "workspace"), title: "Pet", expiresAt: Date.now.addingTimeInterval(30))
        var ledger = VoiceCallLedger()
        let ringing = try XCTUnwrap(ledger.invite(invite))
        if pushFirst {
            system.delayReport = true
            return (app, phone, system, audio, invite, ledger)
        }
        phone.receive(.state(ringing), from: "host")
        phone.receive(.state(ringing), from: "host")
        XCTAssertEqual(system.calls, [invite.id])
        return (app, phone, system, audio, invite, ledger)
    }

    private func push(_ invite: VoiceCallInvitation, app: MobileAppState) throws -> [AnyHashable: Any] {
        let registration = try XCTUnwrap(app.pairedDesktops.first?.voipRegistrationID)
        return ["callID": invite.id.uuidString, "registrationID": registration.uuidString,
                "host": invite.host, "caller": invite.title, "expiresAt": Int(invite.expiresAt.timeIntervalSince1970)]
    }

    func testPushAndDirectInvitationShareOneReportAndWaitForHostBeforeAnswering() async throws {
        let answer = expectation(description: "Authenticated Mac receives answer")
        var answers = 0
        var (app, phone, system, audio, invite, ledger) = try setupCall(pushFirst: true) { payload, _ in
            if case .voiceCall(.action(_, .answer, _)) = payload { answers += 1; answer.fulfill() }
        }
        let payload = try push(invite, app: app)
        var completions = 0
        phone.receivePush(payload) { completions += 1 }
        phone.receivePush(payload) { completions += 1 }
        XCTAssertEqual(system.calls, [invite.id])
        XCTAssertEqual(completions, 0)
        var accepted: [Bool] = []
        phone.performAnswer(invite.id) { accepted.append($0) }
        await Task.yield()
        XCTAssertEqual(answers, 0)
        let ringing = try XCTUnwrap(ledger.state(for: invite.id))
        phone.receive(.state(ringing), from: invite.host)
        system.completeReport?(nil)
        XCTAssertEqual(completions, 2)
        await fulfillment(of: [answer], timeout: 2)
        let state = try XCTUnwrap(ledger.apply(.answer, id: invite.id, from: app.localPublicKeyHex))
        phone.receive(.state(state), from: invite.host)
        phone.mediaConnected(invite.id)
        XCTAssertEqual(accepted, [true])
        XCTAssertTrue(audio.changes.isEmpty)
        phone.activated(true, id: invite.id)
        XCTAssertEqual(audio.changes, [true])
        XCTAssertEqual(system.calls, [invite.id])
        phone.performEnd(invite.id)
    }

    func testCancellationDuringCallKitReportEndsOnceAndIgnoresLatePushAndAudio() async throws {
        var (app, phone, system, audio, invite, ledger) = try setupCall(pushFirst: true)
        let payload = try push(invite, app: app)
        var completions = 0
        phone.receivePush(payload) { completions += 1 }
        var accepted: [Bool] = []
        phone.performAnswer(invite.id) { accepted.append($0) }
        let terminal = try XCTUnwrap(ledger.finish(invite.id, reason: .cancelled))
        phone.receive(.state(terminal), from: invite.host)
        XCTAssertEqual(accepted, [false])
        XCTAssertTrue(system.ends.isEmpty)
        system.completeReport?(nil)
        phone.activated(true, id: invite.id)
        phone.mediaConnected(invite.id)
        phone.receivePush(payload) { completions += 1 }
        XCTAssertEqual(completions, 2)
        XCTAssertEqual(system.calls, [invite.id])
        XCTAssertEqual(system.ends, [invite.id])
        XCTAssertTrue(audio.changes.isEmpty)
        XCTAssertNil(phone.current)
    }

    func testCallKitReportingErrorCompletesPushAndKeepsCaptureIdle() throws {
        let (app, phone, system, audio, invite, _) = try setupCall(pushFirst: true)
        var completions = 0
        phone.receivePush(try push(invite, app: app)) { completions += 1 }
        system.completeReport?(NSError(domain: "CallKit", code: 1))
        phone.activated(true, id: invite.id)
        XCTAssertEqual(completions, 1)
        XCTAssertNil(phone.current)
        XCTAssertTrue(audio.changes.isEmpty)
    }

    func testPushTokenOfferRequiresExplicitMacSupportAndARegistrationID() {
        let registration = MobileVoicePushRegistration()
        let app = MobileAppState()
        app.pairedDesktops = []
        let token = Data(repeating: 7, count: 32)
        registration.updated(token, app: app)
        var desktop = PairedDesktop(pubkeyHex: "host", voiceCalls: .init(outgoing: true, incoming: true),
                                    voipRegistrationID: UUID(), displayName: "Mac", pairedAt: .now)
        XCTAssertNil(registration.capabilities(for: desktop).pushToken)
        desktop.voiceCalls = .init(outgoing: true, incoming: true, canRegisterPhone: true)
        let offered = registration.capabilities(for: desktop)
        XCTAssertTrue(offered.supports(.agent))
        XCTAssertEqual(offered.incomingRegistrationID, desktop.voipRegistrationID)
        XCTAssertEqual(offered.pushToken?.token, token)
        desktop.voipRegistrationID = nil
        XCTAssertNil(registration.capabilities(for: desktop).pushToken)
        XCTAssertFalse(registration.capabilities(for: desktop).supports(.agent))
    }

    func testCancellationFirstFailsAnswerAndRejectsLateActivationAndReplay() async throws {
        var (app, phone, system, audio, invite, ledger) = try setupCall()
        defer { withExtendedLifetime(app) {} }
        var results: [Bool] = []
        phone.performAnswer(invite.id) { results.append($0) }
        await Task.yield()
        let ended = try XCTUnwrap(ledger.finish(invite.id, reason: .cancelled))
        phone.receive(.state(ended), from: invite.host)
        let answer = try XCTUnwrap(ledger.apply(.answer, id: invite.id, from: app.localPublicKeyHex))
        phone.receive(.state(answer), from: invite.host)
        phone.activated(true, id: invite.id)
        phone.mediaConnected(invite.id)
        phone.reconcile()
        phone.receive(.state(ended), from: invite.host)
        XCTAssertEqual(results, [false])
        XCTAssertEqual(system.ends, [invite.id])
        XCTAssertEqual(system.calls, [invite.id])
        XCTAssertNil(phone.current)
        XCTAssertTrue(audio.changes.isEmpty)
    }

    func testAcceptedAnswerFulfillsBeforeActivationAndHangupStopsIO() async throws {
        var (app, phone, system, audio, invite, ledger) = try setupCall()
        var results: [Bool] = []
        phone.performAnswer(invite.id) { results.append($0) }
        await Task.yield()
        let accepted = try XCTUnwrap(ledger.apply(.answer, id: invite.id, from: app.localPublicKeyHex))
        phone.receive(.state(accepted), from: invite.host)
        phone.mediaConnected(invite.id)
        XCTAssertEqual(results, [true])
        XCTAssertTrue(audio.changes.isEmpty)
        phone.activated(true, id: UUID())
        XCTAssertTrue(audio.changes.isEmpty)
        phone.activated(true, id: invite.id)
        phone.activated(true, id: invite.id)
        XCTAssertEqual(audio.changes, [true])
        let ended = try XCTUnwrap(ledger.finish(invite.id, reason: .cancelled))
        XCTAssertEqual(ended.phase, .ended(.hungUp))
        phone.receive(.state(ended), from: invite.host)
        phone.activated(true, id: invite.id)
        phone.receive(.state(accepted), from: invite.host)
        XCTAssertEqual(audio.changes, [true, false])
        XCTAssertEqual(system.ends, [invite.id])
        XCTAssertNil(phone.current)
    }

    func testReconnectRestoresCaptureOnlyAfterFreshHostStateAndMedia() async throws {
        let requested = expectation(description: "Phone requests fresh call state")
        var requestID: UUID?
        var (app, phone, system, audio, invite, ledger) = try setupCall(connectionTimeout: .seconds(1)) { payload, _ in
            if case let .voiceCall(.action(_, .reconcile, id)) = payload {
                requestID = id
                requested.fulfill()
            }
        }
        phone.performAnswer(invite.id) { XCTAssertTrue($0) }
        await Task.yield()
        let accepted = try XCTUnwrap(ledger.apply(.answer, id: invite.id, from: app.localPublicKeyHex))
        phone.receive(.state(accepted), from: invite.host)
        phone.mediaConnected(invite.id)
        phone.activated(true, id: invite.id)
        phone.lostConnection()
        XCTAssertEqual(audio.changes, [true, false])
        phone.reconcile()
        await fulfillment(of: [requested], timeout: 1)
        let confirmation = try XCTUnwrap(requestID)
        phone.mediaDisconnected(invite.id)
        phone.receive(.state(accepted), from: invite.host)
        phone.receive(.state(accepted.replying(to: UUID())), from: invite.host)
        XCTAssertFalse(phone.current?.hostConfirmed == true)
        phone.receive(.state(accepted.replying(to: confirmation)), from: invite.host)
        XCTAssertEqual(audio.changes, [true, false])
        phone.mediaConnected(invite.id)
        try await Task.sleep(for: .milliseconds(1150))
        XCTAssertEqual(audio.changes, [true, false, true])
        XCTAssertEqual(phone.current?.id, invite.id)
        XCTAssertTrue(system.ends.isEmpty)
        phone.performEnd(invite.id)
    }

    func testUnansweredReconciliationTimesOutAndLateMediaStaysIdle() async throws {
        var (app, phone, system, audio, invite, ledger) = try setupCall(connectionTimeout: .milliseconds(200))
        phone.performAnswer(invite.id) { XCTAssertTrue($0) }
        await Task.yield()
        let accepted = try XCTUnwrap(ledger.apply(.answer, id: invite.id, from: app.localPublicKeyHex))
        phone.receive(.state(accepted), from: invite.host)
        phone.mediaConnected(invite.id)
        phone.activated(true, id: invite.id)
        phone.lostConnection()
        phone.reconcile()
        try await Task.sleep(for: .milliseconds(350))
        phone.receive(.state(accepted), from: invite.host)
        phone.mediaConnected(invite.id)
        phone.activated(true, id: invite.id)
        XCTAssertEqual(system.ends, [invite.id])
        XCTAssertNil(phone.current)
        XCTAssertEqual(audio.changes, [true, false])
    }
}
