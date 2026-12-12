import Foundation
import CryptoKit
import RxCodeCore

/// On-the-wire shape of a sealed APNs blob.
///
/// Carried under `enc` for visible alerts and under `encWidget` for silent
/// home-screen widget refreshes. The envelope is content-agnostic — it only
/// holds the sender pubkey, nonce, and ciphertext, never the plaintext shape.
///
/// The same `SessionCrypto.seal/open` primitive used for relay envelopes is
/// reused here, so the recipient only needs the device's long-term Curve25519
/// private key plus the sender's pubkey to decrypt the payload.
public struct EncryptedAlert: Codable, Sendable {
    public let v: Int
    public let from: String
    public let nonce: String
    public let ct: String

    public init(v: Int = 1, from: String, nonce: Data, ct: Data) {
        self.v = v
        self.from = from
        self.nonce = nonce.base64EncodedString()
        self.ct = ct.base64EncodedString()
    }

    public var nonceData: Data? { Data(base64Encoded: nonce) }
    public var ciphertextData: Data? { Data(base64Encoded: ct) }
}

public struct NotificationAgentAvatar: Codable, Sendable, Equatable {
    public let name: String
    public let webP: Data

    public init(name: String, webP: Data) {
        self.name = name
        self.webP = webP
    }
}

/// Plaintext shape of the decrypted alert. The NSE rewrites the visible
/// `aps.alert.title` and `aps.alert.body` from these fields.
public struct AlertPlaintext: Codable, Sendable {
    public let title: String
    public let body: String
    public let sessionID: String?
    public let projectID: UUID?
    public let kind: String?
    public let notificationID: UUID?
    public let agentAvatar: NotificationAgentAvatar?

    public init(
        title: String,
        body: String,
        sessionID: String? = nil,
        projectID: UUID? = nil,
        kind: String? = nil,
        notificationID: UUID? = nil,
        agentAvatar: NotificationAgentAvatar? = nil
    ) {
        self.title = title
        self.body = body
        self.sessionID = sessionID
        self.projectID = projectID
        self.kind = kind
        self.notificationID = notificationID
        self.agentAvatar = agentAvatar
    }
}

/// Plaintext shape of a sealed home-screen widget snapshot, mirroring the
/// fields the desktop pushes for `RxCodeWidgetData`. Every field except
/// `updatedAt` is optional so a usage-only or job-count-only push still merges
/// cleanly into the device's stored snapshot.
public struct UsageWidgetCardPayload: Codable, Sendable {
    public var id: String
    public var title: String
    public var value: String
    public var detail: String
    public var fetchedAt: Double
    public init(id: String, title: String, value: String, detail: String, fetchedAt: Double) {
        self.id = id; self.title = title; self.value = value; self.detail = detail; self.fetchedAt = fetchedAt
    }
    /// Account for JSON and double base64 overhead in the encrypted APNs envelope.
    public static func bounded(_ input: [Self]) -> [Self] {
        var cards = Array(input.prefix(3))
        while !cards.isEmpty && ((try? JSONEncoder().encode(cards).count) ?? Int.max) > 1500 {
            cards.removeLast()
        }
        return cards
    }

}

public struct WidgetSnapshotPayload: Codable, Sendable {
    public let usageCards: [UsageWidgetCardPayload]?
    /// Number of in-progress jobs, or `nil` to leave the stored value untouched.
    public let jobs: Int?
    /// Claude Code 5-hour utilization (0...100), or `nil` to leave untouched.
    public let cc: Double?
    /// Claude Code 7-day utilization (0...100), or `nil` to leave untouched.
    public let ccWeekly: Double?
    /// Codex 5-hour utilization (0...100), or `nil` to leave untouched.
    public let codex: Double?
    /// Codex 7-day utilization (0...100), or `nil` to leave untouched.
    public let codexWeekly: Double?
    /// When the desktop produced this snapshot, unix seconds.
    public let updatedAt: Double

    public init(
        usageCards: [UsageWidgetCardPayload]? = nil,
        jobs: Int? = nil,
        cc: Double? = nil,
        ccWeekly: Double? = nil,
        codex: Double? = nil,
        codexWeekly: Double? = nil,
        updatedAt: Double
    ) {
        self.usageCards = usageCards
        self.jobs = jobs
        self.cc = cc
        self.ccWeekly = ccWeekly
        self.codex = codex
        self.codexWeekly = codexWeekly
        self.updatedAt = updatedAt
    }
}

public enum APNsCrypto {
    /// Keeps optional avatar artwork from making an otherwise deliverable push too large.
    public static func pushEnvelope(
        for payload: NotificationPayload,
        sender: Curve25519.KeyAgreement.PrivateKey,
        recipient: Curve25519.KeyAgreement.PublicKey,
        maximumEnvelopeBytes: Int
    ) throws -> String {
        func encode(avatar: NotificationAgentAvatar?) throws -> String {
            let plaintext = AlertPlaintext(
                title: payload.title, body: payload.body, sessionID: payload.sessionID,
                projectID: payload.projectID, kind: payload.kind.rawValue, notificationID: payload.notificationID,
                agentAvatar: avatar
            )
            let envelope = try seal(plaintext: plaintext, sender: sender, recipient: recipient)
            return try JSONEncoder().encode(envelope).base64EncodedString()
        }
        if let avatar = payload.agentAvatar {
            let enriched = try encode(avatar: avatar)
            if enriched.utf8.count <= maximumEnvelopeBytes { return enriched }
            // Transparent artwork can have a large lossless alpha channel even at low
            // quality. Reduce dimensions and check the actual sealed size each time.
            for (size, quality) in [(36, 60), (28, 50), (22, 40), (16, 30), (12, 20)] {
                guard let data = WebPEncoder.encode(
                    imageData: avatar.webP, quality: Float(quality), maxPixelSize: size
                ), data.count < avatar.webP.count else { continue }
                let smaller = try encode(avatar: NotificationAgentAvatar(name: avatar.name, webP: data))
                if smaller.utf8.count <= maximumEnvelopeBytes { return smaller }
            }
        }
        return try encode(avatar: nil)
    }

    /// Seal any `Encodable` value into the content-agnostic `EncryptedAlert`
    /// envelope. Backs both the alert and widget paths below.
    public static func sealValue<T: Encodable>(
        _ value: T,
        sender: Curve25519.KeyAgreement.PrivateKey,
        recipient: Curve25519.KeyAgreement.PublicKey
    ) throws -> EncryptedAlert {
        let data = try JSONEncoder().encode(value)
        let (nonce, ct) = try SessionCrypto.seal(plaintext: data, sender: sender, recipient: recipient)
        return EncryptedAlert(from: sender.publicKey.rawRepresentation.hexString, nonce: nonce, ct: ct)
    }

    /// Open an `EncryptedAlert` envelope into a value of the requested type.
    /// The `from` field tells the recipient which peer pubkey is the sender.
    public static func openValue<T: Decodable>(
        _ type: T.Type,
        envelope: EncryptedAlert,
        recipient: Curve25519.KeyAgreement.PrivateKey,
        sender: Curve25519.KeyAgreement.PublicKey
    ) throws -> T {
        guard let nonce = envelope.nonceData, let ct = envelope.ciphertextData else {
            throw SessionCrypto.CryptoError.openFailed
        }
        let raw = try SessionCrypto.open(
            ciphertext: ct,
            nonce: nonce,
            recipient: recipient,
            sender: sender
        )
        return try JSONDecoder().decode(T.self, from: raw)
    }

    /// Desktop side: seal an alert for a paired mobile.
    public static func seal(
        plaintext: AlertPlaintext,
        sender: Curve25519.KeyAgreement.PrivateKey,
        recipient: Curve25519.KeyAgreement.PublicKey
    ) throws -> EncryptedAlert {
        try sealValue(plaintext, sender: sender, recipient: recipient)
    }

    /// NSE side: open a sealed alert. The `from` field tells the NSE which
    /// stored peer pubkey to use as the sender.
    public static func open(
        envelope: EncryptedAlert,
        recipient: Curve25519.KeyAgreement.PrivateKey,
        sender: Curve25519.KeyAgreement.PublicKey
    ) throws -> AlertPlaintext {
        try openValue(AlertPlaintext.self, envelope: envelope, recipient: recipient, sender: sender)
    }

    /// Desktop side: seal a widget snapshot for a paired mobile.
    public static func sealWidget(
        _ snapshot: WidgetSnapshotPayload,
        sender: Curve25519.KeyAgreement.PrivateKey,
        recipient: Curve25519.KeyAgreement.PublicKey
    ) throws -> EncryptedAlert {
        try sealValue(snapshot, sender: sender, recipient: recipient)
    }

    /// App side: open a sealed widget snapshot in the background-push handler.
    public static func openWidget(
        envelope: EncryptedAlert,
        recipient: Curve25519.KeyAgreement.PrivateKey,
        sender: Curve25519.KeyAgreement.PublicKey
    ) throws -> WidgetSnapshotPayload {
        try openValue(WidgetSnapshotPayload.self, envelope: envelope, recipient: recipient, sender: sender)
    }
}
