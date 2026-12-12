import Foundation

public extension CloudConversationMember {
    var mentionHandle: String { slug.flatMap { $0.isEmpty ? nil : $0 } ?? name }

    func isMentioned(in text: String) -> Bool {
        guard memberType == "agent" else { return false }
        return Set([name, mentionHandle]).contains { alias in
            guard !alias.isEmpty else { return false }
            let escaped = NSRegularExpression.escapedPattern(for: alias)
            return text.range(of: "(?<![\\p{L}\\p{N}_.+-])@\(escaped)(?![\\p{L}\\p{N}_-])",
                              options: [.regularExpression, .caseInsensitive]) != nil
        }
    }
}

public struct CloudAgentMention: Identifiable {
    public let id = UUID()
    public let draft: String
    public let token: ActiveAtMention

    public init?(draft: String, cursor: Int) {
        guard let token = ProjectMentionMatcher.activeMention(in: draft, cursorUTF16Offset: cursor,
                                                              allowSpaceInQuery: false) else { return nil }
        self.draft = draft
        self.token = token
    }

    public func inserting(_ member: CloudConversationMember) -> (text: String, cursor: Int) {
        let space = draft[token.range.upperBound...].first == " " ? "" : " "
        let handle = "@\(member.mentionHandle)\(space)"
        let text = draft.replacingCharacters(in: token.range, with: handle)
        return (text, token.utf16Range.location + member.mentionHandle.utf16.count + 2)
    }
}
