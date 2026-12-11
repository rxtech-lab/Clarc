import Foundation

/// The tools an agent uses to talk to the user in its own conversation. In an
/// agent conversation only these calls reach the user: each text call is one
/// chat bubble, files arrive as attachments and a tapback reacts to one of the
/// user's messages. The agent's plain reply text stays private.
public enum AgentMessagingTool {
    public enum Kind: String, CaseIterable, Sendable {
        case text = "ide__agent_send_text"
        case image = "ide__agent_send_image"
        case attachment = "ide__agent_send_attachment"
        case tapback = "ide__agent_tapback"

        /// Whether the call shows a bubble, so the conversation shows the
        /// typing indicator while it is on its way.
        public var deliversBubble: Bool { self != .tapback }
    }

    /// Every tool name, as RxCode's IDE server offers them.
    public static let names: Set<String> = Set(Kind.allCases.map(\.rawValue))

    /// Days the phone copy of a sent file stays in storage.
    public static let fileRetentionDays = 7

    /// Longest text one bubble carries.
    public static let textLimit = 4000

    /// Reactions the tapback tool accepts; `remove` takes a reaction back.
    public static let reactions = ["love", "like", "dislike", "laugh", "emphasize", "question", "remove"]

    /// The messaging tool a chat call is, however the runtime prefixed it
    /// (`mcp__rxcode-ide__ide__agent_send_text`, a Codex MCP wrapper, …).
    public static func kind(of toolCall: ToolCall) -> Kind? {
        let identifier = toolCall.actionNameIdentifier.lowercased()
        let name = toolCall.name.lowercased()
        return Kind.allCases.first { identifier.hasSuffix($0.rawValue) || name.hasSuffix($0.rawValue) }
    }

    /// The call's own arguments. A raw Codex item carries them under `arguments`.
    public static func arguments(of toolCall: ToolCall) -> [String: JSONValue] {
        switch toolCall.input["arguments"] {
        case .object(let arguments):
            return arguments
        case .string(let json):
            if let data = json.data(using: .utf8),
               let arguments = try? JSONDecoder().decode([String: JSONValue].self, from: data) {
                return arguments
            }
            return toolCall.input
        default:
            return toolCall.input
        }
    }

    /// The text a text call sends, or `nil` before its arguments arrive or when it failed.
    public static func text(of toolCall: ToolCall) -> String? {
        guard kind(of: toolCall) == .text, toolCall.result == nil || !toolCall.isError else { return nil }
        let text = arguments(of: toolCall)["text"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? nil : text
    }

    /// The user message a text call replies to, when it quotes one.
    public static func replyQuote(of toolCall: ToolCall) -> String? {
        let quote = arguments(of: toolCall)["reply_to"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return quote.isEmpty ? nil : quote
    }

    /// The reaction and quoted user message of a tapback call. `reaction` is
    /// `remove` when the agent takes its reaction back.
    public static func tapback(of toolCall: ToolCall) -> (reaction: String, quote: String)? {
        guard kind(of: toolCall) == .tapback, toolCall.result == nil || !toolCall.isError else { return nil }
        let arguments = arguments(of: toolCall)
        guard let reaction = arguments["reaction"]?.stringValue?.lowercased(), reactions.contains(reaction),
              let quote = arguments["message"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !quote.isEmpty else { return nil }
        return (reaction, quote)
    }

    /// Most images one image call sends; they show as one stack of photos.
    public static let imageLimit = 10

    /// The first file an image or attachment call delivered, read from its result.
    public static func sentFile(of toolCall: ToolCall) -> AgentSentFile? {
        sentFiles(of: toolCall).first
    }

    /// Every file an image or attachment call delivered, in the order sent.
    public static func sentFiles(of toolCall: ToolCall) -> [AgentSentFile] {
        guard let kind = kind(of: toolCall), kind == .image || kind == .attachment,
              !toolCall.isError, let result = toolCall.result,
              let file = AgentSentFile.decode(result) else { return [] }
        return file.allFiles
    }
}

/// What an image or attachment call returns: the copy RxCode keeps on the Mac
/// and when the phone copy expires. The encrypted phone copy's capability is
/// added only to the copy of the message sent to paired devices.
public struct AgentSentFile: Codable, Sendable, Equatable {
    public var kind: String
    public var name: String
    /// The copy on the Mac, which the conversation shows.
    public var file: String
    public var expiresAt: Date?
    public var transfer: AgentFileTransfer?
    /// Upright pixel size of an image, measured when it was sent.
    public var width: Int?
    public var height: Int?
    /// Every image of a call that sent several, this one first. The first
    /// image stays at the top level so older readers still show one photo.
    public var images: [AgentSentFile]?

    public var isImage: Bool { kind == "image" }

    /// This file, or every image of a call that sent several.
    public var allFiles: [AgentSentFile] {
        guard let images, !images.isEmpty else { return [self] }
        return images.filter { !$0.file.isEmpty }
    }

    public init(kind: String, name: String, file: String, expiresAt: Date? = nil, transfer: AgentFileTransfer? = nil,
                width: Int? = nil, height: Int? = nil, images: [AgentSentFile]? = nil) {
        self.kind = kind
        self.name = name
        self.file = file
        self.expiresAt = expiresAt
        self.transfer = transfer
        self.width = width
        self.height = height
        self.images = images
    }

    /// One result for the files a call sent: a single file as is, several as
    /// the first one with all of them under `images`.
    public static func combined(_ files: [AgentSentFile]) -> AgentSentFile? {
        guard var first = files.first else { return nil }
        first.images = files.count > 1 ? files.map { var file = $0; file.images = nil; return file } : nil
        return first
    }

    /// The attachment a conversation shows for this file.
    public var attachment: AttachmentInfo {
        AttachmentInfo(name: name, path: file, type: isImage ? "image" : "file", transfer: transfer,
                       width: width, height: height)
    }

    private enum CodingKeys: String, CodingKey {
        case kind, name, file, transfer, width, height, images
        case expiresAt = "phone_copy_expires_at"
    }

    /// Reads a result, also when a runtime kept the MCP envelope
    /// (`{"content":[{"type":"text","text":"…"}]}`) around it.
    public static func decode(_ json: String) -> AgentSentFile? {
        let trimmed = json.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = trimmed.data(using: .utf8) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let file = try? decoder.decode(AgentSentFile.self, from: data), !file.file.isEmpty { return file }
        if let envelope = try? JSONDecoder().decode(JSONValue.self, from: data) {
            let texts = (envelope["content"]?.arrayValue ?? envelope.arrayValue ?? []).compactMap { $0["text"]?.stringValue }
            for text in texts where text != json {
                if let file = decode(text) { return file }
            }
        }
        return nil
    }

    public func encoded() -> String {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(self)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }
}

/// An encrypted copy of a file in Flowcy's transfer storage. The ticket reads
/// it and the key decrypts it; both travel only over the paired channel.
public struct AgentFileTransfer: Codable, Sendable, Equatable, Hashable {
    public var ticket: String
    public var key: Data
    public var size: Int
    public var filename: String
    public var expiresAt: Date?

    public init(ticket: String, key: Data, size: Int, filename: String, expiresAt: Date?) {
        self.ticket = ticket
        self.key = key
        self.size = size
        self.filename = filename
        self.expiresAt = expiresAt
    }

    private enum CodingKeys: String, CodingKey {
        case ticket, key, size, filename
        case expiresAt = "expires_at"
    }
}

extension ChatMessage {
    /// Whether the agent talked to the user through the messaging tools here.
    public var usesAgentMessagingTools: Bool {
        blocks.contains { $0.toolCall.map { AgentMessagingTool.kind(of: $0) != nil } ?? false }
    }
}
