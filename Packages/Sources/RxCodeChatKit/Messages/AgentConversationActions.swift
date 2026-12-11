import Foundation
import RxCodeCore
import SwiftUI
#if os(iOS)
import UIKit
#endif

// MARK: - Tapbacks

/// A messaging-app reaction to a conversation message.
public nonisolated enum AgentTapback: String, CaseIterable, Identifiable, Sendable {
    case love, like, dislike, laugh, emphasize, question

    public var id: String { rawValue }

    public var emoji: String {
        switch self {
        case .love: "❤️"
        case .like: "👍"
        case .dislike: "👎"
        case .laugh: "😂"
        case .emphasize: "‼️"
        case .question: "❓"
        }
    }

    /// The verb used in the message the agent receives, as in "Loved “…”".
    var verb: String {
        switch self {
        case .love: "Loved"
        case .like: "Liked"
        case .dislike: "Disliked"
        case .laugh: "Laughed at"
        case .emphasize: "Emphasized"
        case .question: "Questioned"
        }
    }

    public var accessibilityName: LocalizedStringResource {
        switch self {
        case .love: "Love"
        case .like: "Like"
        case .dislike: "Dislike"
        case .laugh: "Ha ha"
        case .emphasize: "Emphasize"
        case .question: "Question"
        }
    }
}

// MARK: - Markup

/// Replies and tapbacks travel as ordinary user messages, so the agent reads
/// them and every synced device shows them, while the agent conversation
/// transcript draws them as a quoted reply and a reaction badge.
public nonisolated enum AgentMessageMarkup {
    static let replyPrefix = "> ↩︎ "
    private static let tapbackMarker = "[Tapback]"
    static let tapbackPrefix = tapbackMarker + " "
    static let ownTapbackPrefix = "[Own message tapback "
    static let removedVerb = "Removed a reaction from"
    /// Longest quote carried in a reply or tapback.
    static let quoteLimit = 160
    /// Characters compared when matching a tapback to the message it reacts to.
    static let keyLength = 100

    /// The quote as one trimmed line, shortened with an ellipsis.
    public static func quote(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return line.count > quoteLimit ? String(line.prefix(quoteLimit - 1)) + "…" : line
    }

    /// A message that replies to `quoted` with `text`.
    public static func reply(to quoted: String, text: String) -> String {
        "\(replyPrefix)\(quote(quoted))\n\n\(text)"
    }

    /// Splits a reply back into the quoted message and the user's text.
    public static func parseReply(_ content: String) -> (quote: String?, text: String) {
        guard content.hasPrefix(replyPrefix) else { return (nil, content) }
        let body = content.dropFirst(replyPrefix.count)
        guard let end = body.range(of: "\n\n") else { return (String(body), "") }
        return (String(body[..<end.lowerBound]), String(body[end.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// A tapback on `quoted`, or its removal when `tapback` is `nil`.
    public static func tapback(_ tapback: AgentTapback?, on quoted: String, ownMessageID: UUID? = nil) -> String {
        let prefix = ownMessageID.map { "\(ownTapbackPrefix)\($0.uuidString)] " } ?? tapbackPrefix
        return "\(prefix)\(tapback?.verb ?? removedVerb) “\(quote(quoted))”"
    }

    static func startsAssistantTapback(_ text: String) -> Bool {
        text.drop(while: \.isWhitespace).hasPrefix(tapbackMarker)
    }

    /// The reaction a message carries: `tapback` is `nil` for a removal.
    public static func parseTapback(_ content: String) -> (tapback: AgentTapback?, quote: String, ownMessageID: UUID?)? {
        guard content.hasSuffix("”") else { return nil }
        let ownMessageID: UUID?
        let body: Substring
        if content.hasPrefix(tapbackPrefix) {
            ownMessageID = nil
            body = content.dropFirst(tapbackPrefix.count).dropLast()
        } else if content.hasPrefix(ownTapbackPrefix), let end = content.range(of: "] "),
                  let id = UUID(uuidString: String(content[content.index(content.startIndex, offsetBy: ownTapbackPrefix.count)..<end.lowerBound])) {
            ownMessageID = id
            body = content[end.upperBound...].dropLast()
        } else {
            return nil
        }
        for verb in AgentTapback.allCases.map(\.verb) + [removedVerb] {
            let lead = "\(verb) “"
            guard body.hasPrefix(lead) else { continue }
            return (AgentTapback.allCases.first { $0.verb == verb }, String(body.dropFirst(lead.count)), ownMessageID)
        }
        return nil
    }

    /// Compares a quote with the bubble it came from, ignoring whitespace and
    /// the shortening of long quotes.
    public static func key(_ text: String) -> String {
        var line = quote(text)
        if line.hasSuffix("…") { line.removeLast() }
        return String(line.prefix(keyLength))
    }
}

// MARK: - Actions

/// What the host does when the user replies to or reacts to a bubble.
public struct AgentConversationActions {
    /// Starts a reply quoting the bubble's text.
    public var reply: (String) -> Void
    /// Sends a tapback on the bubble's text, or removes it when `nil`.
    /// `nil` hides tapbacks, for threads that can't receive them.
    public var react: ((AgentTapback?, String, UUID?) -> Void)?

    public init(reply: @escaping (String) -> Void, react: ((AgentTapback?, String, UUID?) -> Void)?) {
        self.reply = reply
        self.react = react
    }
}

extension EnvironmentValues {
    @Entry public var agentConversationActions: AgentConversationActions? = nil
}

// MARK: - Reply preview

/// The quote shown above the composer while a reply is being written.
public struct AgentReplyComposerPreview: View {
    let quote: String
    let onCancel: () -> Void

    public init(quote: String, onCancel: @escaping () -> Void) {
        self.quote = quote
        self.onCancel = onCancel
    }

    public var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrowshape.turn.up.left.fill")
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 1) {
                Text("Replying to")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(quote)
                    .font(.caption)
                    .lineLimit(2)
                    .foregroundStyle(.primary)
            }
            Spacer(minLength: 4)
            Button(action: onCancel) {
                Image(systemName: "xmark.circle.fill")
                    .font(.body)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Cancel Reply")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("agent-reply-preview")
    }
}

extension EnvironmentValues {
    @Entry var requestAgentMessageDeletion: ((AgentMessageDeletion) -> Void)? = nil
}

extension View {
    /// Presents confirmation at the transcript host, outside reusable message cells.
    public func agentMessageDeletion(
        enabled: Bool = true,
        perform: @escaping (AgentMessageDeletion) async throws -> Void
    ) -> some View {
        modifier(AgentMessageDeletionPresentation(enabled: enabled, perform: perform))
    }
}

private struct AgentMessageDeletionPresentation: ViewModifier {
    let enabled: Bool
    let perform: (AgentMessageDeletion) async throws -> Void
    @State private var selection: AgentMessageDeletion?
    @State private var confirmsDeletion = false
    @State private var isDeleting = false
    @State private var error: String?

    func body(content: Content) -> some View {
        content
            .environment(\.requestAgentMessageDeletion, enabled && !isDeleting ? { deletion in
                selection = deletion
                confirmsDeletion = true
            } : nil)
            .alert("Delete Message?", isPresented: $confirmsDeletion, presenting: selection) { deletion in
                Button("Delete", role: .destructive) { delete(deletion) }
                Button("Cancel", role: .cancel) { selection = nil }
            } message: { _ in
                Text("This message will be removed from the conversation.")
            }
            .overlay(alignment: .top) {
                if isDeleting {
                    ProgressView("Deleting Message…")
                        .padding(12)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                        .padding(.top, 8)
                }
            }
            .alert("Couldn’t Delete Message", isPresented: Binding(
                get: { error != nil },
                set: { if !$0 { error = nil } }
            )) {
                Button("OK", role: .cancel) { error = nil }
            } message: {
                Text(error ?? "")
            }
    }

    private func delete(_ deletion: AgentMessageDeletion) {
        selection = nil
        isDeleting = true
        Task {
            defer { isDeleting = false }
            do {
                try await perform(deletion)
                #if os(iOS)
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                #endif
            } catch {
                self.error = error.localizedDescription
                #if os(iOS)
                UINotificationFeedbackGenerator().notificationOccurred(.error)
                #endif
            }
        }
    }
}

struct AgentMessageDeleteMenu: ViewModifier {
    @Environment(\.requestAgentMessageDeletion) private var requestDeletion
    let deletion: AgentMessageDeletion?

    @ViewBuilder func body(content: Content) -> some View {
        if let deletion, let requestDeletion {
            content
                .contextMenu {
                    Button("Delete", systemImage: "trash", role: .destructive) { requestDeletion(deletion) }
                }
                .accessibilityAction(named: Text("Delete")) { requestDeletion(deletion) }
        } else {
            content
        }
    }
}
