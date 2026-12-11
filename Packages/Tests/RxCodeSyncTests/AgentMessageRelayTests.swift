import CryptoKit
import Foundation
import RxCodeCore
import Testing
@testable import RxCodeSync

struct AgentMessageRelayTests {
    private let desktop = DeviceIdentity(privateKey: .init())
    private let phone = DeviceIdentity(privateKey: .init())
    private let stranger = DeviceIdentity(privateKey: .init())
    private let endpoint = URL(string: "https://relaycode.rxlab.app/agent-messages")!

    @Test func sealedTranscriptBindsThePairScopeAndEventID() throws {
        let sender = AgentMessageRelay(endpoint: endpoint, identity: desktop, peer: phone.publicKey, scope: "agent-session")
        let receiver = AgentMessageRelay(endpoint: endpoint, identity: phone, peer: desktop.publicKey, scope: "agent-session")
        let differentSession = AgentMessageRelay(endpoint: endpoint, identity: phone, peer: desktop.publicKey, scope: "other-session")
        let differentDevice = AgentMessageRelay(endpoint: endpoint, identity: stranger, peer: desktop.publicKey, scope: "agent-session")
        #expect(try sender.streamCapability() == receiver.streamCapability())
        #expect(try receiver.streamCapability() != differentSession.streamCapability())
        #expect(try receiver.streamCapability() != differentDevice.streamCapability())

        let event = AgentMessageRelay.Event(id: UUID(), update: .init(
            sessionID: "agent-session",
            kind: .messageAppended,
            message: ChatMessage(role: .assistant, content: "Private transcript"),
            agentRelayRevision: 42
        ), requiresSnapshot: false)
        let serialized = try sender.seal(event)
        #expect(!String(decoding: serialized, as: UTF8.self).contains("Private transcript"))
        #expect(!String(decoding: serialized, as: UTF8.self).contains("agent-session"))
        let entry = AgentMessageRelay.Entry(id: event.id, cursor: "1", envelope: serialized)
        #expect(try receiver.open(entry).update.message == event.update.message)
        #expect(try receiver.open(entry).update.agentRelayRevision == 42)
        #expect(throws: (any Error).self) { try differentSession.open(entry) }
        #expect(throws: (any Error).self) { try differentDevice.open(entry) }
        #expect(throws: AgentRelayError.self) {
            try receiver.open(.init(id: UUID(), cursor: "1", envelope: serialized))
        }
        let retry = try sender.seal(event)
        #expect(serialized != retry)
        #expect(try receiver.open(.init(id: event.id, cursor: "1", envelope: retry)).id == event.id)
    }

    @Test func unrelatedUpdatesCannotBeSealed() throws {
        let sender = AgentMessageRelay(endpoint: endpoint, identity: desktop, peer: phone.publicKey, scope: "agent-session")
        let wrongSession = SessionUpdatePayload(sessionID: "project-session", kind: .statusChanged, agentRelayRevision: 1)
        let fileEdits = SessionUpdatePayload(sessionID: "agent-session", kind: .statusChanged, fileEditsChanged: true, agentRelayRevision: 2)
        let unsequenced = SessionUpdatePayload(sessionID: "agent-session", kind: .statusChanged)
        for update in [wrongSession, fileEdits, unsequenced] {
            #expect(throws: AgentRelayError.self) {
                try sender.seal(.init(id: UUID(), update: update, requiresSnapshot: false))
            }
        }
    }

    @Test func sendsCredentialsOnlyToHostedTLSRelays() {
        #expect(AgentMessageRelay.endpoint(for: URL(string: "wss://relaycode.rxlab.app/ws?pubkey=ignored")!) == endpoint)
        #expect(AgentMessageRelay.endpoint(for: URL(string: "wss://relay.rxlab.app")!)?.host == "relay.rxlab.app")
        for url in ["ws://relaycode.rxlab.app", "wss://relaycode.rxlab.app.other.test", "wss://relaycode.rxlab.app:8787", "wss://other.test"] {
            #expect(AgentMessageRelay.endpoint(for: URL(string: url)!) == nil)
        }
    }

    @Test func oldPeersDecodeWithoutAgentRelayCapabilities() throws {
        let decoder = JSONDecoder()
        let update = try decoder.decode(SessionUpdatePayload.self, from: Data(#"{"sessionID":"old","kind":"statusChanged"}"#.utf8))
        let snapshot = try decoder.decode(SnapshotPayload.self, from: Data(#"{"projects":[],"sessions":[]}"#.utf8))
        let hub = try decoder.decode(AgentHubSnapshot.self, from: Data("{}".utf8))
        #expect(update.agentRelayRevision == nil)
        #expect(snapshot.agentRelayRevision == nil)
        #expect(hub.supportsAgentRelay == nil)
        #expect(hub.agentRelayAccountTag == nil)
    }

    @Test func matchesOnlyTheSharedAccountAcrossPairedClients() throws {
        let tag = AgentRelayAccount.tag(for: "shared")
        let sent = AgentHubSnapshot(supportsAgentRelay: true, agentRelayAccountTag: tag)
        let received = try JSONDecoder().decode(AgentHubSnapshot.self, from: JSONEncoder().encode(sent))
        #expect(received.agentRelayAccountTag == AgentRelayAccount.tag(for: "shared"))
        #expect(received.agentRelayAccountTag != AgentRelayAccount.tag(for: "different"))
    }
}
