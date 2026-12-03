import Foundation
import RxCodeCore
import XCTest
@testable import RxCodeSync

final class VoiceCallTests: XCTestCase {
    let now = Date(timeIntervalSinceReferenceDate: 100_000)

    func invitation(id: UUID = UUID(), endpoints: Set<String> = ["A", "B"]) -> VoiceCallInvitation {
        VoiceCallInvitation(id: id, origin: .agent, host: "Mac", endpoints: endpoints,
                            conversation: .thread(projectID: UUID(), sessionID: "chat", provider: .codex),
                            title: "Build review", expiresAt: now.addingTimeInterval(30))
    }

    func testOptionalCapabilitiesAndVersionedEnvelope() throws {
        let decoder = JSONDecoder()
        let old = try decoder.decode(RequestSnapshotPayload.self, from: Data("{}".utf8))
        XCTAssert(old.voiceCalls == nil)
        let snapshot = try decoder.decode(SnapshotPayload.self, from: Data(#"{"projects":[],"sessions":[]}"#.utf8))
        XCTAssert(snapshot.voiceCalls == nil)
        let out = VoiceCallCapabilities(outgoing: true, incoming: false)
        XCTAssert(out.supports(.phone) && !out.supports(.agent))
        XCTAssert(!VoiceCallCapabilities(outgoing: true, incoming: true, version: 2).supports(.agent))
        let sent = VoiceCallControl.dial(invitation())
        let data = try JSONEncoder().encode(Payload.voiceCall(sent))
        guard case .voiceCall(let received) = try decoder.decode(Payload.self, from: data) else {
            XCTFail("Missing voice control")
            return
        }
        XCTAssert(sent == received)
        let newer = try decoder.decode(Payload.self, from: Data(#"{"type":"voice_call_v2","data":{}}"#.utf8))
        XCTAssert(newer.logName == "voice_call_v2")
    }

    func testIncomingCallCarriesCallerArtworkBeforeTheAgentHubLoads() throws {
        let profile = AgentProfile(name: "Bello")
        let artwork = VoiceCallAvatar(symbol: profile.symbol, colorHex: profile.colorHex, png: Data([1, 2, 3]))
        let invite = VoiceCallInvitation(origin: .agent, host: "Mac", endpoints: ["A"],
                                         conversation: .thread(projectID: profile.id, sessionID: "chat", provider: .codex),
                                         title: profile.name, expiresAt: now.addingTimeInterval(30),
                                         agentProfileID: profile.id, avatar: artwork)
        var ledger = VoiceCallLedger()
        let ringing = try XCTUnwrap(ledger.invite(invite, now: now))
        let data = try JSONEncoder().encode(VoiceCallControl.state(ringing))
        var phone = VoiceCallEndpoint(id: invite.id, host: "Mac", endpoint: "A")
        XCTAssertTrue(try phone.receive(JSONDecoder().decode(VoiceCallControl.self, from: data), from: "Mac", now: now))
        XCTAssertEqual(phone.invitation?.title, "Bello")
        XCTAssertEqual(phone.invitation?.avatar, artwork)
    }

    func testCancelFirstAndReplay() throws {
        let invite = invitation()
        var host = VoiceCallLedger()
        let ringing = try XCTUnwrap(host.invite(invite, now: now))
        let ended = try XCTUnwrap(host.finish(invite.id, reason: .cancelled, now: now))
        XCTAssert(host.apply(.answer, id: invite.id, from: "A", now: now) == ended)
        XCTAssert(host.invite(invite, now: now) == ended)
        XCTAssert(host.invite(invitation(id: invite.id), now: now) == nil)
        var phone = VoiceCallEndpoint(id: invite.id, host: "Mac", endpoint: "A")
        XCTAssert(phone.receive(.state(ended), from: "Mac", now: now))
        phone.setAudioActive(true, for: invite.id)
        XCTAssert(!phone.receive(.state(ringing), from: "Mac", now: now))
        XCTAssert(phone.phase == .ended(.cancelled) && !phone.captureAllowed)
    }

    func testThreadWorkspaceIsOptionalOnTheWireAndCannotBeRebound() throws {
        enum LegacyConversation: Codable, Equatable {
            case thread(projectID: UUID, sessionID: String, provider: AgentProvider)
        }
        let project = UUID()
        let old = LegacyConversation.thread(projectID: project, sessionID: "native-session", provider: .codex)
        let decoder = JSONDecoder(), encoder = JSONEncoder()
        let unscoped = try decoder.decode(VoiceCallConversation.self, from: encoder.encode(old))
        let scoped = try XCTUnwrap(unscoped.inWorkspace("original"))
        XCTAssertEqual(try decoder.decode(VoiceCallConversation.self, from: encoder.encode(scoped)), scoped)
        XCTAssertEqual(try decoder.decode(LegacyConversation.self, from: encoder.encode(scoped)), old)
        XCTAssertNil(scoped.inWorkspace("other"))
        XCTAssertNotEqual(scoped, unscoped.inWorkspace("other"))
    }

    func testReconnectionRequiresTheCurrentHostReplyAndSupportsLegacyHosts() throws {
        let invite = invitation()
        var host = VoiceCallLedger()
        _ = host.invite(invite, now: now)
        let accepted = try XCTUnwrap(host.apply(.answer, id: invite.id, from: "A", now: now))
        var phone = VoiceCallEndpoint(id: invite.id, host: "Mac", endpoint: "A")
        XCTAssertTrue(phone.receive(.state(accepted), from: "Mac", now: now))
        phone.setAudioActive(true, for: invite.id)
        phone.lostConnection()
        let first = try XCTUnwrap(phone.requestReconciliation(expectsEcho: true))
        phone.lostConnection()
        let latest = try XCTUnwrap(phone.requestReconciliation(expectsEcho: true))
        XCTAssertNotEqual(first, latest)
        XCTAssertFalse(phone.receive(.state(accepted.replying(to: first)), from: "Mac", now: now))
        XCTAssertFalse(phone.receive(.state(accepted.replying(to: latest)), from: "Other Mac", now: now))
        XCTAssertFalse(phone.receive(.state(accepted), from: "Mac", now: now))
        XCTAssertFalse(phone.captureAllowed)
        let reply = VoiceCallControl.state(accepted.replying(to: latest))
        let decoded = try JSONDecoder().decode(VoiceCallControl.self, from: JSONEncoder().encode(reply))
        XCTAssertTrue(phone.receive(decoded, from: "Mac", now: now))
        XCTAssertTrue(phone.captureAllowed)
        XCTAssertFalse(phone.receive(decoded, from: "Mac", now: now))
        phone.lostConnection()
        XCTAssertFalse(phone.receive(.state(accepted), from: "Mac", now: now))
        XCTAssertNil(phone.requestReconciliation(expectsEcho: false))
        XCTAssertTrue(phone.receive(.state(accepted), from: "Mac", now: now))
        XCTAssertTrue(phone.captureAllowed)
        phone.lostConnection()
        let last = try XCTUnwrap(phone.requestReconciliation(expectsEcho: true))
        let ended = try XCTUnwrap(host.finish(invite.id, reason: .hungUp, now: now))
        XCTAssertTrue(phone.receive(.state(ended), from: "Mac", now: now))
        XCTAssertFalse(phone.receive(.state(accepted.replying(to: last)), from: "Mac", now: now))
        XCTAssertFalse(phone.captureAllowed)
    }

    func testAnswerFirstAndRacingPhones() throws {
        let invite = invitation()
        var host = VoiceCallLedger()
        let ringing = try XCTUnwrap(host.invite(invite, now: now))
        let accepted = try XCTUnwrap(host.apply(.answer, id: invite.id, from: "A", now: now))
        XCTAssert(host.apply(.answer, id: invite.id, from: "B", now: now) == accepted)
        XCTAssert(host.apply(.end, id: invite.id, from: "B", now: now) == accepted)
        XCTAssert(host.apply(.decline, id: invite.id, from: "B", now: now) == accepted)
        XCTAssert(host.apply(.answer, id: invite.id, from: "C", now: now) == nil)
        XCTAssert(accepted.phase(for: "B") == .ended(.answeredElsewhere))
        var phone = VoiceCallEndpoint(id: invite.id, host: "Mac", endpoint: "A")
        XCTAssert(!phone.receive(.state(accepted), from: "someone else", now: now))
        XCTAssert(phone.receive(.state(accepted), from: "Mac", now: now))
        XCTAssert(!phone.captureAllowed)
        phone.setAudioActive(true, for: UUID())
        XCTAssert(!phone.captureAllowed)
        phone.setAudioActive(true, for: invite.id)
        XCTAssert(phone.captureAllowed)
        XCTAssert(!phone.receive(.state(ringing), from: "Mac", now: now))
        let ended = try XCTUnwrap(host.finish(invite.id, reason: .cancelled, now: now))
        XCTAssert(ended.phase == .ended(.hungUp))
        XCTAssertEqual(ended.phase(for: "B"), .ended(.answeredElsewhere))
        XCTAssert(phone.receive(.state(ended), from: "Mac", now: now))
        phone.setAudioActive(true, for: invite.id)
        XCTAssert(!phone.captureAllowed)
    }

    func testExpiryAndPartialDecline() throws {
        let invite = invitation()
        var host = VoiceCallLedger()
        _ = host.invite(invite, now: now)
        let firstDecline = try XCTUnwrap(host.apply(.decline, id: invite.id, from: "A", now: now))
        XCTAssert(firstDecline.phase == .ringing)
        XCTAssert(firstDecline.phase(for: "A") == .ended(.declined))
        XCTAssert(host.apply(.answer, id: invite.id, from: "A", now: now) == firstDecline)
        let expired = host.apply(.answer, id: invite.id, from: "B", now: invite.expiresAt)
        XCTAssert(expired?.phase == .ended(.expired))
        XCTAssert(host.apply(.reconcile, id: invite.id, from: "B", now: invite.expiresAt) == expired)
        XCTAssert(host.invite(invite, now: invite.expiresAt.addingTimeInterval(120))?.phase == .ended(.expired))
    }

    func testMediaRequiresSelectedEndpointAndAuthenticatedAudioFingerprint() throws {
        let invite = invitation()
        var ledger = VoiceCallLedger()
        _ = ledger.invite(invite, now: now)
        let state = try XCTUnwrap(ledger.apply(.answer, id: invite.id, from: "A", now: now))
        let hash = Array(repeating: "3C", count: 32).joined(separator: ":")
        let sdp = "v=0\r\nm=audio 9 UDP/TLS/RTP/SAVPF 111\r\na=fingerprint:sha-256 \(hash)\r\n"
        XCTAssertEqual(VoiceCallMedia.fingerprint(of: sdp), hash)
        XCTAssertNil(VoiceCallMedia.fingerprint(of: sdp + "m=video 9 UDP/TLS/RTP/SAVPF 96\r\n"))
        XCTAssertNil(VoiceCallMedia.fingerprint(of: sdp.replacingOccurrences(of: hash, with: "FF")))
        XCTAssertNil(VoiceCallMedia.fingerprint(of: sdp + sdp.replacingOccurrences(of: "3C", with: "FF")))
        let media = VoiceCallMedia(id: invite.id, host: "Mac", endpoint: "A", signal: .offer(sdp: sdp, fingerprint: hash, relay: nil))
        XCTAssertTrue(media.matches(state, sender: "Mac", local: "A"))
        XCTAssertFalse(media.matches(state, sender: "Mac", local: "B"))
        XCTAssertFalse(media.matches(state, sender: "B", local: "Mac"))
        let ended = try XCTUnwrap(ledger.finish(invite.id, reason: .cancelled, now: now))
        XCTAssertFalse(media.matches(ended, sender: "A", local: "Mac"))
        let data = try JSONEncoder().encode(Payload.voiceCallMedia(media))
        guard case .voiceCallMedia(let decoded) = try JSONDecoder().decode(Payload.self, from: data) else { return XCTFail("Missing media message") }
        XCTAssertEqual(decoded, media)
    }
}
