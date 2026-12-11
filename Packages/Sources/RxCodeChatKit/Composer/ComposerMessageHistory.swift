import Foundation
import RxCodeCore

/// Walks sent messages newest first and saves the draft for the return trip.
public struct ComposerMessageHistory {
    private var offset = 0
    private var draft = ""

    public init() {}

    public mutating func previous(in messages: [String], currentText: String) -> String? {
        guard !messages.isEmpty else { return nil }
        if offset == 0 { draft = currentText }
        offset = min(offset + 1, messages.count)
        return messages[messages.count - offset]
    }

    public mutating func next(in messages: [String]) -> String? {
        guard offset > 0 else { return nil }
        offset = min(offset - 1, messages.count)
        return offset == 0 ? draft : messages[messages.count - offset]
    }

    public static func agentMessages(in messages: [ChatMessage]) -> [String] {
        messages.compactMap { message in
            guard message.role == .user, !message.isLegacyAgentNotice, !message.isCompactBoundary,
                  !message.hidesAgentBubble("user-text") else { return nil }
            let content = message.content
            guard AgentMessageMarkup.parseTapback(content) == nil else { return nil }
            let text = AgentMessageMarkup.parseReply(content).text
            return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
        }
    }
}
