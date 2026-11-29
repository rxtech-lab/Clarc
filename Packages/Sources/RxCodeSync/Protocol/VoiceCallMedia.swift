import Foundation

/// Sent only inside an authenticated paired sync envelope, after endpoint selection.
public struct VoiceCallMedia: Codable, Equatable, Sendable {
    public struct Relay: Codable, Equatable, Sendable {
        public let urls: [String]
        public let username: String
        public let credential: String
        public let expiresAt: Date
        public init(urls: [String], username: String, credential: String, expiresAt: Date) {
            self.urls = urls; self.username = username; self.credential = credential; self.expiresAt = expiresAt
        }
    }
    public enum Signal: Codable, Equatable, Sendable {
        case ready
        case offer(sdp: String, fingerprint: String, relay: Relay?)
        case answer(sdp: String, fingerprint: String)
        case candidate(sdp: String, mid: String?, line: Int32)
    }
    public let id: UUID
    public let host: String
    public let endpoint: String
    public let signal: Signal
    public init(id: UUID, host: String, endpoint: String, signal: Signal) {
        self.id = id; self.host = host; self.endpoint = endpoint; self.signal = signal
    }

    public func matches(_ state: VoiceCallState, sender: String, local: String) -> Bool {
        state.invitation.id == id && state.invitation.host == host && state.phase == .accepted(endpoint: endpoint)
            && ((local == host && sender == endpoint) || (local == endpoint && sender == host))
    }

    /// Reject mixed fingerprints and media sections other than DTLS-SRTP audio.
    public static func fingerprint(of sdp: String) -> String? {
        guard sdp.utf8.count < 131_072 else { return nil }
        let lines = sdp.split(whereSeparator: \.isNewline)
        let media = lines.filter { $0.hasPrefix("m=") }
        guard media.count == 1, media[0].hasPrefix("m=audio "), media[0].split(separator: " ").dropFirst(2).first == "UDP/TLS/RTP/SAVPF" else { return nil }
        let prefix = "a=fingerprint:sha-256 "
        let fields = lines.filter { $0.hasPrefix("a=fingerprint:") }
        guard !fields.isEmpty, fields.allSatisfy({ $0.hasPrefix(prefix) }) else { return nil }
        let hashes = Set(fields.map { $0.dropFirst(prefix.count).uppercased() })
        guard hashes.count == 1, let hash = hashes.first else { return nil }
        let bytes = hash.split(separator: ":", omittingEmptySubsequences: false)
        guard bytes.count == 32, bytes.allSatisfy({ $0.utf8.count == 2 && $0.allSatisfy(\.isHexDigit) }) else { return nil }
        return hash
    }
}
