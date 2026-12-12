import Foundation

public struct GroupMember: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    public var name: String
    public let cloud: Bool
    public var active: Bool

    public init(id: String, name: String, cloud: Bool, active: Bool = true) {
        self.id = id
        self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.cloud = cloud
        self.active = active
    }
}

public enum GroupPhase: String, Codable, Sendable, CaseIterable {
    case queued, waitingForHost, running, awaitingApproval, complete, failed, reassignmentRequired, unconfirmedStart

    public var occupiesSlot: Bool { [.running, .awaitingApproval, .unconfirmedStart].contains(self) }
    public var label: String {
        switch self {
        case .queued: "Queued"
        case .waitingForHost: "Waiting for host"
        case .running: "Running"
        case .awaitingApproval: "Awaiting approval"
        case .complete: "Complete"
        case .failed: "Failed"
        case .reassignmentRequired: "Reassignment required"
        case .unconfirmedStart: "Unconfirmed start"
        }
    }
}

/// The composer ID or (parent, call) is the receipt. Keep it after job pruning.
/// A new attempt has its own Agent Hub job and delivery ID.
public struct GroupAssignment: Identifiable, Codable, Hashable, Sendable {
    public let id: UUID
    public let messageID: UUID
    public let parentID: UUID?
    public let callID: String?
    public let senderID: String?
    public let sender: String
    public var recipientID: String
    public var recipient: String
    public let text: String
    public var attemptID: UUID
    public var phase: GroupPhase
    public var reply: String?
    public var replyID: UUID?
    /// A recorded dispatch survives loss or pruning of the Agent Hub file.
    public var dispatched: Bool?
    public var approval: GroupApproval?
}

public struct GroupApproval: Codable, Hashable, Sendable {
    public let id: String
    public let handoff: GroupHandoff
    public let reply: String
}

public struct GroupHandoff: Codable, Hashable, Sendable {
    public let callID: String
    public let recipientID: String
    public let text: String

    public init(callID: String, recipientID: String, text: String) {
        self.callID = callID
        self.recipientID = recipientID
        self.text = text
    }
}

public struct GroupCommand: Codable, Sendable {
    public enum Action: String, Codable, Sendable {
        case create, send, note, retry, reassign, remove, resolve, approve, deny
    }
    public var action: Action
    public var id = UUID()
    public var groupID: UUID
    public var projectID: UUID?
    public var members: [GroupMember]?
    public var recipientID: String?
    public var text: String
    public var approvalID: String?
    public var handoff: GroupHandoff?
    public var attemptID: UUID?
    public var cloud: Bool

    public init(_ action: Action, groupID: UUID, text: String = "", recipientID: String? = nil, cloud: Bool = false) {
        self.action = action
        self.groupID = groupID
        self.text = text
        self.recipientID = recipientID
        self.cloud = cloud
    }
}

public struct GroupFailure: LocalizedError, Sendable {
    public let errorDescription: String?
    public init(_ text: String) { errorDescription = text }
}

public struct ProjectGroup: Codable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public let projectID: UUID
    public let title: String
    public let cloud: Bool
    public var members: [GroupMember]
    public var defaultID: String
    public var notes = ""
    public var assignments: [GroupAssignment] = []
    public var revision = 1

    public init(_ command: GroupCommand) throws {
        guard command.action == .create, let project = command.projectID,
              let roster = command.members, !roster.isEmpty, roster.count <= 32,
              let first = command.recipientID, roster.contains(where: { $0.id == first }),
              command.cloud == roster.contains(where: \.cloud),
              !command.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw GroupFailure("Choose a project, group name and default member.")
        }
        guard roster.allSatisfy({ !$0.name.isEmpty && $0.active && !$0.id.isEmpty }),
              Set(roster.map(\.id)).count == roster.count,
              Set(roster.map { $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }).count == roster.count else {
            throw GroupFailure("Choose distinct member names.")
        }
        id = command.groupID
        projectID = project
        title = command.text
        cloud = command.cloud
        members = roster
        defaultID = first
    }

    public func member(_ id: String) -> GroupMember? { members.first { $0.id == id && $0.active } }

    public mutating func apply(_ command: GroupCommand) throws {
        guard command.groupID == id, !cloud, !command.cloud else { throw GroupFailure("Wrong group owner.") }
        switch command.action {
        case .approve, .deny: throw GroupFailure("Use the provider approval prompt for local work.")
        case .create: return
        case .send:
            if assignments.contains(where: { $0.messageID == command.id && $0.parentID == nil }) { return }
            try enqueue(command.text, recipient: command.recipientID ?? defaultID, messageID: command.id)
        case .note: notes = command.text
        case .remove:
            guard let target = command.recipientID else { throw GroupFailure("Choose a member.") }
            remove(target)
        case .resolve, .retry, .reassign:
            guard let i = assignments.firstIndex(where: { $0.attemptID == command.attemptID }) else { return }
            let task = assignments[i]
            if command.action == .resolve, task.phase == .unconfirmedStart {
                assignments[i].phase = member(task.recipientID) == nil ? .reassignmentRequired : .failed
            } else {
                guard (command.action == .retry && [.unconfirmedStart, .failed].contains(task.phase))
                        || (command.action == .reassign && task.phase == .reassignmentRequired),
                      let target = member(command.recipientID ?? task.recipientID),
                      !ancestors(task.parentID).contains(target.id) else { throw GroupFailure("This attempt is no longer available.") }
                assignments[i].recipientID = target.id
                assignments[i].recipient = target.name
                assignments[i].attemptID = UUID()
                assignments[i].phase = .queued
                assignments[i].dispatched = nil
                assignments[i].reply = nil
                assignments[i].replyID = nil
            }
        }
        revision += 1
    }

    public mutating func remove(_ id: String) {
        guard let i = members.firstIndex(where: { $0.id == id && $0.active }) else { return }
        members[i].active = false
        if defaultID == id { defaultID = members.first(where: \.active)?.id ?? "" }
        for j in assignments.indices where assignments[j].recipientID == id &&
            (assignments[j].phase == .queued || (assignments[j].phase == .running && assignments[j].dispatched != true)) {
            assignments[j].phase = .reassignmentRequired
        }
        revision += 1
    }

    public func ancestors(_ parent: UUID?) -> [String] {
        var result: [String] = []
        var next = parent
        while let id = next, let item = assignments.first(where: { $0.id == id }), result.count < 6 {
            result.append(item.recipientID)
            next = item.parentID
        }
        return result
    }

    private mutating func enqueue(_ body: String, recipient: String, messageID: UUID, parent: GroupAssignment? = nil,
                                  callID: String? = nil) throws {
        let chain = ancestors(parent?.id)
        guard !chain.contains(recipient), chain.count < 6 else { throw GroupFailure("Handoff cycle or depth limit.") }
        guard let target = member(recipient), !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw GroupFailure("Choose an active member and enter a task.")
        }
        assignments.append(.init(id: UUID(), messageID: messageID, parentID: parent?.id, callID: callID,
                                 senderID: parent?.recipientID, sender: parent?.recipient ?? "You",
                                 recipientID: target.id, recipient: target.name, text: body, attemptID: UUID(), phase: .queued))
    }

    public mutating func handoff(attempt: UUID, callID: String, recipient: String, text: String) throws {
        guard let parent = assignments.first(where: { $0.attemptID == attempt }), !callID.isEmpty else {
            throw GroupFailure("Unknown assignment.")
        }
        if assignments.contains(where: { $0.parentID == parent.id && $0.callID == callID }) { return }
        guard !cloud, parent.phase == .running, member(parent.recipientID) != nil else { throw GroupFailure("Inactive sender.") }
        try enqueue(text, recipient: recipient, messageID: UUID(), parent: parent, callID: callID)
        revision += 1
    }

    public mutating func grant() -> GroupAssignment? {
        guard !cloud, !assignments.contains(where: { $0.phase.occupiesSlot }),
              let i = assignments.firstIndex(where: { $0.phase == .queued }) else { return nil }
        assignments[i].phase = .running
        revision += 1
        return assignments[i]
    }

    public mutating func record(_ phase: GroupPhase, attempt: UUID, reply: String? = nil) {
        guard !cloud, let i = assignments.firstIndex(where: { $0.attemptID == attempt && $0.phase.occupiesSlot }),
              assignments[i].phase != phase else { return }
        let eligible = member(assignments[i].recipientID) != nil
        // Removal revokes the right to post. It cannot cancel a provider start.
        guard phase.occupiesSlot || phase == .complete || phase == .failed else { return }
        assignments[i].phase = eligible || phase.occupiesSlot ? phase : .reassignmentRequired
        if eligible, !phase.occupiesSlot, let reply {
            assignments[i].reply = reply
            assignments[i].replyID = attempt
        }
        revision += 1
    }

    public func prompt(for task: GroupAssignment) -> String {
        let history = assignments.filter { $0.id != task.id && $0.reply != nil }.suffix(24).map {
            "\($0.sender) → \($0.recipient): \($0.text)\n\($0.recipient) [\($0.phase.label)]: \($0.reply ?? "")"
        }.joined(separator: "\n")
        return """
        You are \(task.recipient) in group \(title) [\(id)]. Use only this group's shared context.
        Members (ID = name): \(members.filter(\.active).map { "\($0.id) = \($0.name)" }.joined(separator: ", "))
        Shared notes: \(notes)
        Earlier work:
        \(history.suffix(48000))
        Assignment from \(task.sender): \(task.text)
        Reply directly. To delegate a follow-up, call ide__group_handoff with recipientID and text.
        Only a successful tool call assigns work. Do not include handoff instructions in your reply.
        """
    }

    /// A mention is an explicit composer selection. Never parse sent prose for work.
    public static func mention(in text: String) -> Range<String.Index>? {
        guard let at = text.lastIndex(of: "@"), at == text.startIndex || text[text.index(before: at)].isWhitespace,
              !text[at...].contains(where: \.isNewline) else { return nil }
        let prefix = text[..<at]
        let line = prefix.split(separator: "\n", omittingEmptySubsequences: false).last ?? ""
        guard !line.trimmingCharacters(in: .whitespaces).hasPrefix(">"),
              !line.hasPrefix("    "), !line.hasPrefix("\t"),
              !line.contains("“"), !line.contains("‘"),
              ["\"", "'", "\u{60}"].allSatisfy({ line.components(separatedBy: $0).count % 2 == 1 }),
              ["~~~", "\u{60}\u{60}\u{60}"].allSatisfy({ prefix.components(separatedBy: $0).count % 2 == 1 }) else { return nil }
        return at..<text.endIndex
    }
}
