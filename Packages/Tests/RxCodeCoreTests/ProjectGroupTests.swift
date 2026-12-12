import Foundation
import Testing
@testable import RxCodeCore

struct ProjectGroupTests {
    private func group() throws -> ProjectGroup {
        var command = GroupCommand(.create, groupID: UUID(), text: "Review", recipientID: "a")
        command.projectID = UUID()
        command.members = [.init(id: "a", name: "Alex", cloud: false), .init(id: "b", name: "Bea", cloud: false)]
        return try ProjectGroup(command)
    }

    @Test func catchUpMergesOverlapsAndRevokesCachedData() throws {
        var g = try group()
        let initial = [g.id: g]
        try g.apply(.init(.send, groupID: g.id, text: "Review"))
        let first = GroupCatchUp.Revision(id: g.id, revision: g.revision, defaultID: g.defaultID,
                                          members: g.members, notes: "Yellow", assignments: g.assignments)
        let active = g.grant()
        let run = try #require(active)
        let second = GroupCatchUp.Revision(id: g.id, revision: g.revision, defaultID: g.defaultID,
                                           members: g.members, notes: nil, assignments: g.assignments)
        g.record(.complete, attempt: run.attemptID, reply: "Reviewed")
        let last = GroupCatchUp.Revision(id: g.id, revision: g.revision, defaultID: g.defaultID,
                                         members: g.members, notes: nil, assignments: g.assignments)
        let result = try GroupCatchUp(authorized: [g.id], groups: [], revisions: [first, second, second, last]).merging(initial)
        #expect(result[g.id]?.assignments == g.assignments)
        #expect(result[g.id]?.notes == "Yellow")
        #expect(throws: CloudAgentClientError.self) {
            try GroupCatchUp(authorized: [g.id], groups: [], revisions: [last]).merging(initial)
        }
        let removed = try GroupCatchUp(authorized: [], groups: [], revisions: [last]).merging(result)
        #expect(removed.isEmpty)
    }

    @Test func quotedMentions() {
        for text in ["\"@Al", "‘@Al", "'@Al", "> @Al", "\u{60}@Al", "~~~swift\n@Al", "\u{60}\u{60}\u{60}\n@Al", "a@b"] {
            #expect(ProjectGroup.mention(in: text) == nil)
        }
        #expect(ProjectGroup.mention(in: "ask @Al") != nil)
    }

    @Test func restartAndHandoff() throws {
        var g = try group()
        try g.apply(.init(.note, groupID: g.id, text: "Use blue"))
        let command = GroupCommand(.send, groupID: g.id, text: "Review '@Bea'")
        try g.apply(command)
        let firstGrant = g.grant()
        let first = try #require(firstGrant)
        try g.handoff(attempt: first.attemptID, callID: "1", recipient: "b", text: "Check")
        try g.handoff(attempt: first.attemptID, callID: "1", recipient: "b", text: "Replay")
        g.record(.unconfirmedStart, attempt: first.attemptID)
        g = try JSONDecoder().decode(ProjectGroup.self, from: JSONEncoder().encode(g))
        #expect(g.grant() == nil)
        g.record(.complete, attempt: first.attemptID, reply: "Keep the title")
        g.record(.complete, attempt: first.attemptID, reply: "Duplicate")
        try g.apply(command)
        #expect(g.assignments.count == 2)
        let secondGrant = g.grant()
        let second = try #require(secondGrant)
        #expect(second.sender == "Alex")
        #expect(g.prompt(for: second).contains("Use blue"))
        #expect(g.prompt(for: second).contains("Keep the title"))
        #expect(throws: GroupFailure.self) {
            try g.handoff(attempt: second.attemptID, callID: "2", recipient: "a", text: "Cycle")
        }
    }

    @Test func membershipChangesBeforeDispatchAndAfterCompletion() throws {
        var g = try group()
        let send = GroupCommand(.send, groupID: g.id, text: "Review")
        try g.apply(send)
        _ = g.grant()
        g.remove("a")
        #expect(g.assignments.first?.phase == .reassignmentRequired)
        var command = GroupCommand(.reassign, groupID: g.id, recipientID: "b")
        command.attemptID = g.assignments.first?.attemptID
        try g.apply(command)
        let grant = g.grant()
        let attempt = try #require(grant?.attemptID)
        g.record(.complete, attempt: attempt, reply: "Done")
        g.members[1].name = "Renamed"
        try g.apply(send)
        #expect(g.assignments.count == 1)
        #expect(g.assignments.first?.recipientID == "b")
        #expect(g.assignments.first?.recipient == "Bea")
    }

    @Test func duplicateDisplayNameAndOwnerMismatchAreRejected() throws {
        let g = try group()
        var create = GroupCommand(.create, groupID: UUID(), text: "Review", recipientID: "a")
        create.projectID = g.projectID
        create.members = g.members
        create.members?[1].name = " ALEX "
        #expect(throws: GroupFailure.self) { try ProjectGroup(create) }
        create.members = g.members
        create.cloud = true
        #expect(throws: GroupFailure.self) { try ProjectGroup(create) }
    }

    @Test func removedRecipientAndRetry() throws {
        var g = try group()
        try g.apply(.init(.send, groupID: g.id, text: "Review"))
        g.remove("a")
        #expect(g.grant() == nil)
        var retry = GroupCommand(.reassign, groupID: g.id, recipientID: "b")
        retry.attemptID = g.assignments.first?.attemptID
        try g.apply(retry)
        let nextGrant = g.grant()
        let next = try #require(nextGrant)
        #expect(next.attemptID != retry.attemptID)
        #expect(next.recipientID == "b")
    }
}
