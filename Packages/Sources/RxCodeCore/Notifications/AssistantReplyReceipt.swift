import CryptoKit
import Foundation

/// Identifies the text that was displayed, including the revision of a streaming reply.
public struct AssistantReplyReceipt: Codable, Hashable, Sendable {
    public let messageID: UUID
    private let bubbleIndex: Int?
    private let textDigest: Data

    public init(messageID: UUID, text: String, bubbleIndex: Int? = nil) {
        self.messageID = messageID
        self.bubbleIndex = bubbleIndex
        let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines)
        textDigest = Data(SHA256.hash(data: Data(normalized.utf8)))
    }

    public static func latestTextMessage(in messages: some BidirectionalCollection<ChatMessage>) -> ChatMessage? {
        messages.last {
            $0.role == .assistant && !$0.isError && !$0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }
}
