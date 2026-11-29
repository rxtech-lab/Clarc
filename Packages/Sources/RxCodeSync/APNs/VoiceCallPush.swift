import CryptoKit
import Foundation

/// The server accepts a new invitation only from the holder of this pairing's delivery credential.
/// Each fresh pairing gets an independent registration ID, even when both devices keep their keys.
public struct VoiceCallPushPair: Sendable {
    public let id: UUID
    private let credential: String
    private let host: String
    private let endpoint: String

    public init(id: UUID, identity: DeviceIdentity, peer: String, isHost: Bool) throws {
        guard let raw = Data(hexString: peer) else { throw URLError(.badURL) }
        let key = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: raw)
        let shared = try identity.privateKey.sharedSecretFromKeyAgreement(with: key)
        let derived = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(id.uuidString.lowercased().utf8),
                                                     sharedInfo: Data("RxCode VoIP delivery v1".utf8), outputByteCount: 32)
        self.id = id
        credential = derived.withUnsafeBytes { Data($0).hexString }
        host = isHost ? identity.publicKeyHex : peer
        endpoint = isHost ? peer : identity.publicKeyHex
    }

    public func register(token: Data, environment: String, accountToken: String? = nil) async throws {
        try await request("PUT", bearer: accountToken ?? credential, fields: [
            "id": id.uuidString, "host": host, "endpoint": endpoint, "token": token.hexString, "environment": environment,
            "credentialHash": Data(SHA256.hash(data: Data(credential.utf8))).hexString
        ])
    }

    public func revoke() async throws {
        try await request("DELETE", bearer: credential, fields: ["id": id.uuidString])
    }

    public func deliver(_ invite: VoiceCallInvitation) async throws {
        guard invite.host == host, invite.origin == .agent, invite.endpoints.contains(endpoint),
              invite.expiresAt > .now else { throw URLError(.cancelled) }
        try await request("POST", bearer: credential, fields: [
            "id": id.uuidString, "host": host, "endpoint": endpoint, "callID": invite.id.uuidString,
            "caller": String(invite.title.prefix(100)), "expiresAt": String(Int(invite.expiresAt.timeIntervalSince1970))
        ])
    }

    private func request(_ method: String, bearer: String, fields: [String: String]) async throws {
        let url = URL(string: "https://www.flowcy.dev/api/v1/notifications/voice-calls")!
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.httpMethod = method
        request.setValue("Bearer " + bearer, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(fields)
        let (_, response) = try await URLSession.shared.data(for: request, delegate: VoicePushRedirectPolicy())
        guard let status = (response as? HTTPURLResponse)?.statusCode, (200..<300).contains(status) else {
            throw URLError(.badServerResponse)
        }
    }
}

private final class VoicePushRedirectPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
