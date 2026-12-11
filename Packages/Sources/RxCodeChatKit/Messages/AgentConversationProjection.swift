import Foundation
import RxCodeCore

/// Turns an agent conversation's stored messages into what the user sees.
///
/// An agent talks to the user only through `AgentMessagingTool` calls: each
/// text call is one bubble, image and attachment calls deliver files, and a
/// tapback call reacts to a user message. Its plain reply text is private.
///
/// Older conversations predate the tools, so plain text stays visible until a
/// turn first uses them. From that turn on, and in every turn still streaming,
/// plain text is hidden. Message ids are kept, so receipts, replies and
/// reactions keep pointing at the same messages.
public nonisolated enum AgentConversationProjection {
    public static func visibleMessages(_ messages: [ChatMessage]) -> [ChatMessage] {
        guard messages.contains(where: { $0.role == .assistant }) else { return messages }
        var result: [ChatMessage] = []
        result.reserveCapacity(messages.count)
        var usedTools = false
        var start = messages.startIndex
        while start < messages.endIndex {
            guard messages[start].role == .assistant else {
                result.append(messages[start])
                start += 1
                continue
            }
            // A turn runs until the user writes again or a response completes;
            // reports and events start turns without a user message.
            var end = start
            while end < messages.endIndex, messages[end].role == .assistant {
                end += 1
                if messages[end - 1].isResponseComplete { break }
            }
            let turn = messages[start..<end]
            if turn.contains(where: { $0.usesAgentMessagingTools || containsMiniApp($0) }) { usedTools = true }
            if usedTools || turn.contains(where: \.isStreaming) {
                result += turn.map(visibleMessage)
            } else {
                result += turn
            }
            start = end
        }
        return result
    }

    private static func containsMiniApp(_ message: ChatMessage) -> Bool {
        message.toolCalls.contains { tool in
            JSONUITool.matches(tool) && JSONUITool.payload(from: tool.input).presentation == .miniApp
        }
    }

    /// One assistant message with its plain text removed and its messaging
    /// calls in place: text calls become text blocks, files become attachments
    /// and the first tapback leads the message as tapback markup.
    public static func visibleMessage(_ message: ChatMessage) -> ChatMessage {
        guard message.role == .assistant, !message.isError, !message.isCompactBoundary else { return message }
        var visible = message
        var blocks: [MessageBlock] = []
        var tapback: MessageBlock?
        for block in message.blocks {
            guard let tool = block.toolCall else { continue }
            switch AgentMessagingTool.kind(of: tool) {
            case .text:
                guard let text = AgentMessagingTool.text(of: tool) else { continue }
                let body = singleBubble(text)
                let shown = AgentMessagingTool.replyQuote(of: tool).map { AgentMessageMarkup.reply(to: $0, text: body) } ?? body
                blocks.append(.text(shown, id: tool.id))
            case .tapback:
                guard tapback == nil, let reaction = AgentMessagingTool.tapback(of: tool) else { continue }
                let quote = reaction.quote.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                let verb = AgentTapback(rawValue: reaction.reaction)?.verb ?? AgentMessageMarkup.removedVerb
                tapback = .text("\(AgentMessageMarkup.tapbackPrefix)\(verb) “\(quote)”", id: tool.id)
            case .image, .attachment:
                guard let file = AgentMessagingTool.sentFile(of: tool),
                      !visible.attachmentPaths.contains(where: { $0.path == file.file }) else { continue }
                visible.attachmentPaths.append(AttachmentInfo(
                    name: file.name, path: file.file, type: file.isImage ? "image" : "file", transfer: file.transfer
                ))
            case nil:
                blocks.append(block)
            }
        }
        visible.blocks = (tapback.map { [$0] } ?? []) + blocks
        return visible
    }

    /// Whether the agent is on its way to a bubble: a text call whose
    /// arguments are still streaming, or a file call still uploading.
    public static func isDeliveringBubble(_ message: ChatMessage) -> Bool {
        guard message.role == .assistant, message.isStreaming else { return false }
        return message.blocks.contains { block in
            guard let tool = block.toolCall, tool.result == nil,
                  let kind = AgentMessagingTool.kind(of: tool), kind.deliversBubble else { return false }
            return kind != .text || AgentMessagingTool.text(of: tool) == nil
        }
    }

    /// A text call is one bubble, so blank lines outside code blocks don't split it.
    static func singleBubble(_ text: String) -> String {
        var lines: [Substring] = []
        var inFence = false
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                inFence.toggle()
            } else if !inFence, trimmed.isEmpty {
                continue
            }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }
}
