import Foundation
import RxCodeCore

/// One atomic workspace snapshot. Mutations run serially off the UI actor.
actor GroupLedger {
    private let root: URL
    private var cached: [ProjectGroup]?
    init(root: URL) { self.root = root }

    func hostKey() throws -> String {
        let url = root.appendingPathComponent("group-host.key")
        if FileManager.default.fileExists(atPath: url.path) { return try String(contentsOf: url, encoding: .utf8) }
        let key = UUID().uuidString + UUID().uuidString
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        guard FileManager.default.createFile(atPath: url.path, contents: Data(key.utf8), attributes: [.posixPermissions: 0o600])
        else { throw GroupFailure("Cannot save this Mac’s group identity.") }
        return key
    }

    func markDispatched(groupID: UUID, attempt: UUID) throws -> Bool {
        guard var groups = cached, let i = groups.firstIndex(where: { $0.id == groupID }),
              let j = groups[i].assignments.firstIndex(where: { $0.attemptID == attempt && $0.phase == .running }),
              groups[i].assignments[j].dispatched != true,
              groups[i].member(groups[i].assignments[j].recipientID) != nil else { return false }
        groups[i].assignments[j].dispatched = true
        groups[i].revision += 1
        try JSONEncoder().encode(groups).write(to: root.appendingPathComponent("project-groups.json"), options: .atomic)
        cached = groups
        return true
    }

    func update(_ command: GroupCommand? = nil, localIDs: Set<String>, outcomes: [UUID: Outcome] = [:], reconcile: Bool = false) throws -> [ProjectGroup] {
        let url = root.appendingPathComponent("project-groups.json")
        if cached == nil {
            cached = FileManager.default.fileExists(atPath: url.path)
                ? try JSONDecoder().decode([ProjectGroup].self, from: Data(contentsOf: url)) : []
        }
        var groups = cached ?? []
        if let command {
            if let i = groups.firstIndex(where: { $0.id == command.groupID }) {
                try groups[i].apply(command)
            } else if command.action == .create {
                groups.append(try ProjectGroup(command))
            } else { throw GroupFailure("Group unavailable.") }
        }
        for i in groups.indices {
            for member in groups[i].members where !localIDs.contains(member.id) { groups[i].remove(member.id) }
            if let task = groups[i].assignments.first(where: { $0.phase.occupiesSlot }) {
                var observed = outcomes[task.attemptID]
                if reconcile, observed == nil, task.dispatched == true {
                    observed = try receipt(groupID: groups[i].id, attempt: task.attemptID)?.result ?? Outcome(phase: .unconfirmedStart)
                }
                if let outcome = observed {
                    var reply = outcome.text
                    if outcome.phase == .complete, let handoff = outcome.handoff, groups[i].member(task.recipientID) != nil {
                        // A result can follow an approval between queue observations.
                        groups[i].record(.running, attempt: task.attemptID)
                        do {
                            try groups[i].handoff(attempt: task.attemptID, callID: handoff.callID,
                                                  recipient: handoff.recipientID, text: handoff.text)
                            if reply?.isEmpty != false { reply = "Handed off." }
                        } catch { reply = (reply ?? "") + "\n" + error.localizedDescription }
                    }
                    groups[i].record(outcome.phase, attempt: task.attemptID, reply: reply)
                }
            }
            _ = groups[i].grant()
        }
        if cached != groups {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try JSONEncoder().encode(groups).write(to: url, options: .atomic)
            cached = groups
        }
        return groups
    }

    nonisolated struct Outcome: Codable, Sendable, Equatable {
        let phase: GroupPhase
        var text: String?
        var handoff: GroupHandoff?
    }

    /// Kept separately from prunable Agent Hub history. The attempt is the stable job ID.
    nonisolated struct Receipt: Codable, Sendable, Equatable {
        let assignment: UUID
        let message: UUID
        let recipient: String
        let jobID: UUID
        var dispatched = false
        var session: String?
        var result: Outcome?
    }

    private func receiptURL(_ groupID: UUID, _ attempt: UUID) -> URL {
        root.appending(path: "GroupReceipts/\(groupID)/\(attempt).json")
    }

    func receipt(groupID: UUID, attempt: UUID) throws -> Receipt? {
        let url = receiptURL(groupID, attempt)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try JSONDecoder().decode(Receipt.self, from: Data(contentsOf: url))
    }

    @discardableResult
    func prepare(groupID: UUID, task: GroupAssignment) throws -> Receipt {
        let saved = Receipt(assignment: task.id, message: task.messageID, recipient: task.recipientID, jobID: task.attemptID)
        if let old = try receipt(groupID: groupID, attempt: task.attemptID) {
            guard old.assignment == saved.assignment, old.message == saved.message,
                  old.recipient == saved.recipient, old.jobID == saved.jobID else {
                throw GroupFailure("Delivery identity changed.")
            }
            return old
        }
        let url = receiptURL(groupID, task.attemptID)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(saved).write(to: url, options: .atomic)
        return saved
    }

    @discardableResult
    func updateReceipt(groupID: UUID, attempt: UUID, start: Bool = false,
                       session: String? = nil, result: Outcome? = nil) throws -> Bool {
        guard var saved = try receipt(groupID: groupID, attempt: attempt), saved.result == nil,
              !start || !saved.dispatched else { return false }
        if start { saved.dispatched = true }
        if let session { saved.session = session }
        if let result, [.complete, .failed].contains(result.phase) { saved.result = result }
        try JSONEncoder().encode(saved).write(to: receiptURL(groupID, attempt), options: .atomic)
        return true
    }
}
