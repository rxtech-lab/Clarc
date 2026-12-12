import Foundation

public struct CloudAgentContact: Codable, Identifiable, Hashable, Sendable {
    public struct Mailbox: Codable, Hashable, Sendable {
        public let address: String
        public let status: String
        public let moderationReason: String?
    }

    public let id: String
    public let userId: String?
    public let name: String
    public var capacities: [String]? = nil
    public let slug: String
    public let bio: String?
    public let instructions: String
    public let modelId: String?
    public let status: String
    public let tag: String
    public let initials: String
    public let flowcyToolsEnabled: Bool?
    public let avatarLive2D: Live2DAvatar?
    public let avatarSticker: CloudStickerPack?
    public let avatarStatus: String
    public let avatarUrl: String?
    public let avatarPrompt: String?
    public let avatarError: String?
    public let avatarUpdatedAt: String?
    public let mailbox: Mailbox?
    public let directConversationId: String?
    public let createdAt: String?
    public let updatedAt: String?
}

public struct CloudAgentModelOption: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let provider: String?
}

public struct CloudConversationMember: Codable, Identifiable, Hashable, Sendable {
    public var id: String { memberKey }
    public let memberType: String
    public let memberId: String
    public let memberKey: String
    public let role: String
    public let name: String
    public let slug: String?
    public let status: String?
}

public struct CloudConversation: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let kind: String
    public let title: String?
    public let lastSeq: Int
    public let lastReadSeq: Int
    public let maxExchangeTurns: Int
    public let stopRequestedAt: String?
    public let lastMessageAt: String?
    public let members: [CloudConversationMember]
    public let createdAt: String
    public let updatedAt: String
}

public struct CloudMessageAttachment: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let filename: String
    public let contentType: String
    public let sizeBytes: Int
    public let downloadPath: String?

    public init(id: String, filename: String, contentType: String, sizeBytes: Int, downloadPath: String? = nil) {
        self.id = id
        self.filename = filename
        self.contentType = contentType
        self.sizeBytes = sizeBytes
        self.downloadPath = downloadPath
    }
}

public struct CloudMessage: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let conversationId: String
    public let seq: Int
    public let senderType: String
    public let senderId: String
    public let senderKey: String?
    public let senderName: String
    public let clientMessageId: String?
    public let text: String
    public let replyToMessageId: String?
    public let mentionedAgentIds: [String]
    public let exchangeId: String?
    public let exchangeTurn: Int?
    public let metadata: [String: JSONValue]?
    public let attachments: [CloudMessageAttachment]
    public let createdAt: String
    public private(set) var agentReadAt: Date?

    /// A POST response or stream echo can arrive after the first read.
    public func preservingRead(from previous: CloudMessage?) -> CloudMessage {
        guard let previous, previous.id == id, previous.conversationId == conversationId,
              let date = previous.agentReadAt, date < (agentReadAt ?? .distantFuture) else { return self }
        var copy = self
        copy.agentReadAt = date
        return copy
    }

    public func applying(_ receipt: CloudAgentReadReceipt) -> CloudMessage? {
        guard senderType == "user", !isDeleted, id == receipt.messageId,
              receipt.seq == nil || receipt.seq == seq,
              let date = receipt.date, date < (agentReadAt ?? .distantFuture) else { return nil }
        var copy = self
        copy.agentReadAt = date
        return copy
    }

    public init(
        id: String,
        conversationId: String,
        seq: Int,
        senderType: String,
        senderId: String,
        senderName: String,
        clientMessageId: String? = nil,
        text: String,
        mentionedAgentIds: [String] = [],
        attachments: [CloudMessageAttachment] = [],
        createdAt: String,
        senderKey: String? = nil,
        replyToMessageId: String? = nil,
        exchangeId: String? = nil,
        exchangeTurn: Int? = nil,
        metadata: [String: JSONValue]? = nil
    ) {
        self.id = id
        self.conversationId = conversationId
        self.seq = seq
        self.senderType = senderType
        self.senderId = senderId
        self.senderName = senderName
        self.clientMessageId = clientMessageId
        self.text = text
        self.mentionedAgentIds = mentionedAgentIds
        self.attachments = attachments
        self.createdAt = createdAt
        self.senderKey = senderKey
        self.replyToMessageId = replyToMessageId
        self.exchangeId = exchangeId
        self.exchangeTurn = exchangeTurn
        self.metadata = metadata
    }
}

public struct CloudContactsPayload: Codable, Sendable {
    public let contacts: [CloudAgentContact]
    public let groups: [CloudConversation]
    public let directConversations: [CloudConversation]

    public init(
        contacts: [CloudAgentContact],
        groups: [CloudConversation],
        directConversations: [CloudConversation]
    ) {
        self.contacts = contacts
        self.groups = groups
        self.directConversations = directConversations
    }
}

/// The first turn started for this specific user message. Older activity
/// broadcasts supply the message ID without a sequence number.
public struct CloudAgentReadReceipt: Codable, Equatable, Sendable {
    public let messageId: String
    public let seq: Int?
    public let readAt: String

    var date: Date? {
        (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(readAt))
            ?? (try? Date.ISO8601FormatStyle().parse(readAt))
    }
}

public struct CloudAgentReplyState: Codable, Equatable, Sendable {
    public struct Turn: Codable, Equatable, Sendable {
        public let agentId: String
        public let status: String

        public init(agentId: String, status: String) {
            self.agentId = agentId
            self.status = status
        }
    }

    public let messageId: String
    public let turns: [Turn]
    public let latestRead: CloudAgentReadReceipt?

    public init(messageId: String, turns: [Turn], latestRead: CloudAgentReadReceipt? = nil) {
        self.latestRead = latestRead
        self.messageId = messageId
        self.turns = turns
    }

    public var isActive: Bool {
        turns.contains { $0.status == "queued" || $0.status == "running" }
    }
}

public struct CloudAgentActivityRecord: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let agentId: String?
    public let conversationId: String?
    public let kind: String
    public let status: String
    public let title: String
    public let error: String?
    public let createdAt: String?
    public let updatedAt: String?
}

public extension CloudMessage {
    var isDeleted: Bool {
        metadata?["deleted"]?.boolValue == true
    }

    var replyQuote: String? {
        guard let raw = metadata?["replyQuote"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return nil }
        return raw
    }

    var isExplicitReply: Bool {
        metadata?["explicitReply"]?.boolValue == true || replyQuote != nil
    }

    var showUIPayload: [String: JSONValue]? {
        guard metadata?["deliveryTool"]?.stringValue == "show_ui",
              let ui = metadata?["ui"]?.objectValue else { return nil }
        return ui
    }

    var createdDate: Date {
        let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        return (try? fractional.parse(createdAt))
            ?? (try? Date.ISO8601FormatStyle().parse(createdAt))
            ?? .now
    }
}

public enum CloudConversationEvent: Equatable, Sendable {
    case messages([CloudMessage], lastReceivedSeq: Int)
    case agentRead(CloudAgentReadReceipt)
    case messagesDeleted([String])
    case cleared(upToSeq: Int)
    case typing(Bool)
    /// Ephemeral pose IDs for the current conversation, keyed by agent ID.
    case agentPoses([String: String])
    case connected
    case reconnecting(String)
    case stopped
    case revoked
}
