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

public struct CloudAgentMention: Equatable {
    public let draft: String
    public let token: ActiveAtMention

    public init?(draft: String, cursor: Int) {
        guard let token = ProjectMentionMatcher.activeMention(in: draft, cursorUTF16Offset: cursor,
                                                              allowSpaceInQuery: false) else { return nil }
        self.draft = draft
        self.token = token
    }

    public func matches(in members: [CloudConversationMember]) -> [CloudConversationMember] {
        members.filter {
            $0.memberType == "agent" && (token.query.isEmpty || $0.name.localizedStandardContains(token.query)
                || $0.mentionHandle.localizedStandardContains(token.query))
        }
    }

    public func replacement(for member: CloudConversationMember) -> String {
        let space = draft[token.range.upperBound...].first == " " ? "" : " "
        return "@\(member.mentionHandle)\(space)"
    }

    public func inserting(_ member: CloudConversationMember) -> (text: String, cursor: Int) {
        let handle = replacement(for: member)
        let text = draft.replacingCharacters(in: token.range, with: handle)
        return (text, token.utf16Range.location + member.mentionHandle.utf16.count + 2)
    }
}

public enum CloudMentionOption: Hashable, Identifiable, Sendable {
    case agent(CloudConversationMember)
    case project(ProjectMentionCandidate)

    public var id: String {
        switch self {
        case .agent(let member): "agent:" + member.memberId
        case .project(let project): "project:" + project.id
        }
    }
}

public extension CloudConversation {
    /// Direct conversations sometimes omit the member slug. Only participants can be addressed.
    func mentionMembers(contacts: [CloudAgentContact]) -> [CloudConversationMember] {
        members.compactMap { member in
            guard member.memberType == "agent", member.status == nil || member.status == "active" else { return nil }
            guard kind == "direct", member.slug?.isEmpty != false,
                  let contact = contacts.first(where: { $0.id == member.memberId }) else { return member }
            return CloudConversationMember(
                memberType: member.memberType, memberId: member.memberId, memberKey: member.memberKey,
                role: member.role, name: member.name, slug: contact.slug, status: member.status
            )
        }
    }
}

public extension CloudAgentMention {
    init?(draft: String, cursor: Int, members: [CloudConversationMember], projects: [ProjectMentionSelection]) {
        guard let token = ProjectMentionMatcher.activeMention(
            in: draft, cursorUTF16Offset: cursor, selectedMentions: projects, searchesRemotely: true
        ), token.query.utf16.count <= 200 else { return nil }
        if token.query.contains(" ") {
            guard !members.contains(where: { token.query.lowercased().hasPrefix($0.mentionHandle.lowercased() + " ") })
            else { return nil }
        }
        self.draft = draft
        self.token = token
    }

    func options(members: [CloudConversationMember], projects: [ProjectMentionCandidate]) -> [CloudMentionOption] {
        matches(in: members).map(CloudMentionOption.agent) + projects.map(CloudMentionOption.project)
    }

    func completing(_ option: CloudMentionOption, projects: [ProjectMentionSelection])
        -> (text: String, cursor: Int, projects: [ProjectMentionSelection]) {
        switch option {
        case .agent(let member):
            let result = inserting(member)
            return (result.text, result.cursor, ProjectMentionMatcher.reconcileSelections(projects, in: result.text))
        case .project(let project):
            let result = ProjectMentionMatcher.applySelection(
                project, in: draft, activeMention: token, existingSelections: projects
            )
            return (result.text, result.cursorUTF16Offset, result.selections)
        }
    }
}

/// Keep resolved project identities alongside the user-visible text, including on retries.
public struct CloudChatMentions: Equatable, Sendable {
    public let projects: [ProjectMentionSelection]
    public let agentIDs: [String]

    public init(text: String, members: [CloudConversationMember], projects: [ProjectMentionSelection], accountID: String?) {
        let selected = ProjectMentionMatcher.reconcileSelections(projects, in: text).filter {
            $0.scope == .flowcyAccount && $0.scopeID == accountID && accountID != nil
        }
        self.projects = selected
        var remaining = text
        for project in selected.reversed() {
            guard let start = project.utf16Location, let range = Range(
                NSRange(location: start, length: project.name.utf16.count + 1), in: remaining
            ) else { continue }
            remaining.replaceSubrange(range, with: " ")
        }
        agentIDs = members.filter { $0.isMentioned(in: remaining) }.map(\.memberId).sorted()
    }

    public static func metadata(projects: [ProjectMentionSelection], replyQuote: String?) -> [String: JSONValue]? {
        var result: [String: JSONValue] = [:]
        if let replyQuote {
            result["explicitReply"] = .bool(true)
            result["replyQuote"] = .string(replyQuote)
        }
        if !projects.isEmpty {
            result["projectMentions"] = .array(projects.map {
                .object(["id": .string($0.id), "name": .string($0.name)])
            })
        }
        return result.isEmpty ? nil : result
    }

    public static func names(members: [CloudConversationMember], messages: [CloudMessage]) -> [String] {
        let projects = messages.flatMap { $0.metadata?["projectMentions"]?.arrayValue ?? [] }
        return members.flatMap { [$0.name, $0.mentionHandle] } + projects.compactMap { $0.objectValue?["name"]?.stringValue }
    }
}
