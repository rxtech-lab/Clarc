import Foundation

/// An encrypted Agent photo delivered through a short-lived S3 presign.
/// The ticket and decryption key travel only with the paired transcript.
public struct AgentPhotoReference: Codable, Sendable, Equatable {
    public let ticket: String
    public let key: Data
    public let filename: String
    public let size: Int
    public let expiresAt: Date

    public init(ticket: String, key: Data, filename: String, size: Int, expiresAt: Date) {
        self.ticket = ticket
        self.key = key
        self.filename = filename
        self.size = size
        self.expiresAt = expiresAt
    }

    public func isExpired(at date: Date = .now) -> Bool {
        date >= expiresAt
    }
}
