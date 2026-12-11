import CryptoKit
import Foundation

public struct AgentRelayEntry: Sendable {
    public let id: UUID
    public let cursor: String
    public let update: SessionUpdatePayload
    public let requiresSnapshot: Bool

    public init(id: UUID, cursor: String, update: SessionUpdatePayload, requiresSnapshot: Bool = false) {
        self.id = id
        self.cursor = cursor
        self.update = update
        self.requiresSnapshot = requiresSnapshot
    }
}

public struct AgentRelayPage: Sendable {
    public let entries: [AgentRelayEntry]
    public let cursor: String
    public let gap: Bool

    public init(entries: [AgentRelayEntry], cursor: String, gap: Bool) {
        self.entries = entries
        self.cursor = cursor
        self.gap = gap
    }
}

public enum AgentRelayAccount {
    public static func tag(for account: String) -> String {
        Data(SHA256.hash(data: Data("rxcode-agent-relay/account/v1\0".utf8) + Data(account.utf8))).hexString
    }
}

public enum AgentRelayError: Error {
    case unavailable
    case http(Int)
    case invalidEvent
}

/// A separate, authenticated HTTPS lane for personal Agent transcripts. The
/// capability identifies the stream to the relay, and is derived independently
/// from the key used to seal each event.
struct AgentMessageRelay: Sendable {
    let endpoint: URL
    let identity: DeviceIdentity
    let peer: Curve25519.KeyAgreement.PublicKey
    let scope: String

    struct Event: Codable {
        let id: UUID
        let update: SessionUpdatePayload
        let requiresSnapshot: Bool
    }

    struct Entry: Codable {
        let id: UUID
        let cursor: String
        let envelope: Data
    }

    struct Page: Codable {
        let entries: [Entry]
        let cursor: String
        let gap: Bool
    }

    private struct AppendBody: Encodable {
        let id: UUID
        let envelope: Data
    }

    private struct Appended: Decodable {
        let cursor: String
    }

    static func endpoint(for relayURL: URL) -> URL? {
        guard let host = relayURL.host?.lowercased(),
              ["relaycode.rxlab.app", "relay.rxlab.app"].contains(host),
              relayURL.scheme?.lowercased() == "wss",
              relayURL.port == nil || relayURL.port == 443,
              relayURL.user == nil, relayURL.password == nil else { return nil }
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.path = "/agent-messages"
        return components.url
    }

    func streamCapability() throws -> String {
        let shared = try identity.privateKey.sharedSecretFromKeyAgreement(with: peer)
        let key = shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: Data(),
            sharedInfo: Data("rxcode-agent-relay/stream/v1\0".utf8) + Data(scope.utf8),
            outputByteCount: 32
        )
        return key.withUnsafeBytes { Data($0).hexString }
    }

    private func encryptionSalt(from sender: String, to recipient: String) -> Data {
        Data("rxcode-agent-relay/event/v1\0\(sender)\(recipient)\0\(scope)".utf8)
    }

    func seal(_ event: Event) throws -> Data {
        guard Self.valid(event, scope: scope) else { throw AgentRelayError.invalidEvent }
        let from = identity.publicKeyHex
        let to = peer.rawRepresentation.hexString
        let sealed = try SessionCrypto.seal(
            plaintext: JSONEncoder().encode(event),
            sender: identity.privateKey,
            recipient: peer,
            salt: encryptionSalt(from: from, to: to)
        )
        return try JSONEncoder().encode(Envelope(to: to, from: from, nonce: sealed.nonce, ct: sealed.ciphertext))
    }

    func open(_ entry: Entry) throws -> AgentRelayEntry {
        let decoder = JSONDecoder()
        let envelope = try decoder.decode(Envelope.self, from: entry.envelope)
        guard envelope.v == 1, envelope.to == identity.publicKeyHex,
              envelope.from == peer.rawRepresentation.hexString,
              let nonce = envelope.nonceData, let ciphertext = envelope.ciphertextData,
              !entry.cursor.isEmpty else { throw AgentRelayError.invalidEvent }
        let plaintext = try SessionCrypto.open(
            ciphertext: ciphertext,
            nonce: nonce,
            recipient: identity.privateKey,
            sender: peer,
            salt: encryptionSalt(from: envelope.from, to: envelope.to)
        )
        let event = try decoder.decode(Event.self, from: plaintext)
        guard event.id == entry.id, Self.valid(event, scope: scope) else { throw AgentRelayError.invalidEvent }
        return AgentRelayEntry(id: event.id, cursor: entry.cursor, update: event.update, requiresSnapshot: event.requiresSnapshot)
    }

    private static func valid(_ event: Event, scope: String) -> Bool {
        let update = event.update
        guard !scope.isEmpty, update.sessionID == scope, update.agentRelayRevision != nil,
              update.summary == nil, update.previousSessionID == nil, update.fileEditsChanged == nil else { return false }
        switch update.kind {
        case .messageAppended, .messageUpdated:
            return update.message != nil && !event.requiresSnapshot
        case .streamingStarted, .streamingFinished, .statusChanged:
            return update.message == nil
        }
    }

    func append(_ event: Event, token: String) async throws {
        var request = try request(url: endpoint, token: token)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(AppendBody(id: event.id, envelope: seal(event)))
        let response: Appended = try await Self.execute(request)
        guard !response.cursor.isEmpty else { throw AgentRelayError.invalidEvent }
    }

    func read(after: String?, token: String) async throws -> AgentRelayPage {
        guard var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
            throw AgentRelayError.unavailable
        }
        if let after, !after.isEmpty { components.queryItems = [URLQueryItem(name: "after", value: after)] }
        guard let url = components.url else { throw AgentRelayError.unavailable }
        let page: Page = try await Self.execute(try request(url: url, token: token))
        let expectedCursor = page.entries.last?.cursor ?? (page.gap ? "" : after ?? "")
        guard page.cursor == expectedCursor,
              Set(page.entries.map(\.cursor)).count == page.entries.count,
              Set(page.entries.map(\.id)).count == page.entries.count else { throw AgentRelayError.invalidEvent }
        return AgentRelayPage(entries: try page.entries.map(open), cursor: page.cursor, gap: page.gap)
    }

    private func request(url: URL, token: String) throws -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(try streamCapability(), forHTTPHeaderField: "X-Agent-Stream")
        return request
    }

    private static func execute<Response: Decodable>(_ request: URLRequest) async throws -> Response {
        let (data, response) = try await URLSession.shared.data(for: request, delegate: NoRedirect())
        guard let http = response as? HTTPURLResponse else { throw AgentRelayError.unavailable }
        guard (200..<300).contains(http.statusCode) else { throw AgentRelayError.http(http.statusCode) }
        return try JSONDecoder().decode(Response.self, from: data)
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }
}
