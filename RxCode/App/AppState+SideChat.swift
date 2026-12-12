import Foundation
import RxCodeChatKit
import RxCodeCore

extension AppState {
    /// Main-thread messages the side chat in `window` has not seen yet, framed
    /// as background for its next turn. `nil` outside a side chat or when the
    /// main thread has nothing new.
    func sideChatContext(in window: WindowState) -> String? {
        guard let parentID = window.sideChatParentSessionID.map(resolveCurrentSessionId) else { return nil }
        let parentMessages = sessionStates[parentID]?.messages ?? []
        let ownMessages = window.currentSessionId.flatMap { sessionStates[resolveCurrentSessionId($0)]?.messages } ?? []
        let title = allSessionSummaries.first { $0.id == parentID }?.title
        return SideChatContext.prompt(parentTitle: title, parentMessages: parentMessages, sideChatMessages: ownMessages)
    }

    /// Attaches transcript text the user selected to the chat's composer or to
    /// a side chat beside the main thread.
    func askAboutSelection(_ text: String, destination: ChatSelectionDestination, in window: WindowState) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        switch destination {
        case .chat:
            window.attachments.append(.selection(trimmed))
            window.requestInputFocus = true
        case .sideChat:
            guard window.currentSessionId != nil else {
                window.attachments.append(.selection(trimmed))
                window.requestInputFocus = true
                return
            }
            window.sideChatSelectionRequest = ChatSelectionRequest(text: trimmed)
            showRightSidebar = true
        }
    }
}

/// Builds the background a side chat receives about its main thread.
enum SideChatContext {
    static let messageCharacterLimit = 4_000
    static let totalCharacterLimit = 48_000

    /// Shares main-thread messages newer than the side chat's last question, so
    /// each main-thread message reaches the side chat once.
    static func prompt(parentTitle: String?, parentMessages: [ChatMessage], sideChatMessages: [ChatMessage]) -> String? {
        let lastShared = sideChatMessages.last { $0.role == .user }?.timestamp
        let unseen = parentMessages.filter { message in
            guard !message.isStreaming || !message.content.isEmpty else { return false }
            return lastShared.map { message.timestamp > $0 } ?? true
        }
        var lines: [String] = []
        var remaining = totalCharacterLimit
        for message in unseen.reversed() {
            guard let line = transcriptLine(for: message) else { continue }
            guard line.count <= remaining else { break }
            lines.insert(line, at: 0)
            remaining -= line.count
        }
        guard !lines.isEmpty else { return nil }
        let omitted = unseen.count - lines.count
        let heading = lastShared == nil
            ? "You are a side chat beside the user's main conversation\(parentTitle.map { " \"\($0)\"" } ?? ""). Here is the main conversation so far."
            : "New messages in the main conversation since your last reply:"
        var body = heading
        if omitted > 0 { body += "\n(\(omitted) earlier messages omitted.)" }
        return """
            <main_conversation>
            \(body)

            \(lines.joined(separator: "\n\n"))
            </main_conversation>
            Use the main conversation as background. Answer the user's message below; do not continue the main conversation's work unless asked.
            """
    }

    private static func transcriptLine(for message: ChatMessage) -> String? {
        guard !message.isCompactBoundary else { return nil }
        var text = message.role == .user
            ? ChatSession.extractDisplayedContent(from: message.content).text
            : message.content
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.count > messageCharacterLimit {
            text = String(text.prefix(messageCharacterLimit)) + "…"
        }
        let tools = Array(Set(message.toolCalls.map(\.displayedToolName))).sorted()
        if !tools.isEmpty {
            text += (text.isEmpty ? "" : "\n") + "[Used tools: \(tools.joined(separator: ", "))]"
        }
        guard !text.isEmpty else { return nil }
        return "\(message.role == .user ? "User" : "Assistant"): \(text)"
    }
}
