import Foundation

/// Messages the user sent an agent close together, read by it as one request.
/// Saved on every change, so a quit during the pause loses nothing.
public struct AgentMessageBatch: Identifiable, Codable, Sendable {
    /// How long after the latest message the agent starts reading.
    public static let quietPeriod: TimeInterval = 0.35
    /// Longest the first message waits, however many follow it.
    public static let maximumDelay: TimeInterval = 1.5

    public struct Message: Identifiable, Codable, Sendable {
        /// Chosen by the sending device. A retry carries the same id.
        public let id: UUID
        /// What the agent reads, with the paths of attached files.
        public let prompt: String
        /// What the conversation shows, kept to put the message back if a quit
        /// came before the conversation was saved.
        public let text: String
        public let attachments: [Attachment.DTO]
        public let receivedAt: Date
        /// Projects explicitly referenced by `@` mention in this message.
        public let referencedProjectIDs: [UUID]?

        public init(
            id: UUID,
            prompt: String,
            text: String,
            attachments: [Attachment] = [],
            receivedAt: Date,
            referencedProjectIDs: [UUID]? = nil
        ) {
            self.id = id
            self.prompt = prompt
            self.text = text
            self.attachments = attachments.map(\.dto)
            self.receivedAt = receivedAt
            self.referencedProjectIDs = referencedProjectIDs?.isEmpty == false ? referencedProjectIDs : nil
        }
    }

    /// Also the id of the turn that reads the batch.
    public let id: UUID
    public let agentId: UUID
    /// The conversation the messages are already shown in.
    public var sessionId: String
    /// In the order the Mac received them.
    public private(set) var messages: [Message]
    /// Set at the cutoff. Nothing joins the batch afterwards.
    public var isClosed: Bool
    /// The batch was handed to the provider. After a quit, whether it arrived is
    /// read from the conversation instead of sending it again.
    public var isDispatched: Bool

    public init(id: UUID = UUID(), agentId: UUID, sessionId: String, first: Message) {
        self.id = id
        self.agentId = agentId
        self.sessionId = sessionId
        messages = [first]
        isClosed = false
        isDispatched = false
    }

    /// When the agent starts reading. Measured on the Mac's clock only.
    public var cutoff: Date {
        let first = messages.first?.receivedAt ?? .distantPast
        let last = messages.last?.receivedAt ?? .distantPast
        return min(last.addingTimeInterval(Self.quietPeriod), first.addingTimeInterval(Self.maximumDelay))
    }

    /// Adds a message that arrived before the cutoff. `false` means it belongs
    /// to the next batch.
    public mutating func append(_ message: Message) -> Bool {
        guard !isClosed, message.receivedAt < cutoff else { return false }
        messages.append(message)
        return true
    }

    /// Adds a later batch the agent will read in the same turn.
    public mutating func absorb(_ later: AgentMessageBatch) {
        messages += later.messages.filter { !contains($0.id) }
    }

    public func contains(_ messageID: UUID) -> Bool { messages.contains { $0.id == messageID } }

    /// All distinct project IDs referenced across the batch's messages, preserving order.
    public var referencedProjectIDs: [UUID] {
        var seen: Set<UUID> = []
        var result: [UUID] = []
        for message in messages {
            for id in message.referencedProjectIDs ?? [] where seen.insert(id).inserted {
                result.append(id)
            }
        }
        return result
    }

    /// The batch as one request, each message kept whole and in order.
    public var prompt: String {
        guard messages.count > 1 else { return messages.first?.prompt ?? "" }
        return "[The user sent \(messages.count) messages in a row. Read them together as one request; a later message can correct an earlier one.]\n\n"
            + messages.enumerated().map { "Message \($0.offset + 1):\n\($0.element.prompt)" }.joined(separator: "\n\n")
    }
}
