import Foundation
import RxCodeCore

/// One message in a studio's refinement sidebar.
nonisolated struct PlanStudioMessage: Codable, Identifiable, Sendable {
    /// A comment on one scene or element, sent with the message.
    nonisolated struct Item: Codable, Hashable, Identifiable, Sendable {
        let id: UUID
        let title: String
        let note: String

        var instruction: String { note.isEmpty ? title : "\(title): \(note)" }
    }

    var id = UUID()
    let isUser: Bool
    let text: String
    var items: [Item] = []
    var settings: DesignRequestSettings?
    var toolCalls: [ToolCall]?

    /// The message as the agent reads it in later turns.
    var context: String {
        (isUser ? "User: " : "You: ") + ([text] + items.map { "- " + $0.instruction }).filter { !$0.isEmpty }.joined(separator: "\n")
    }

    static func history(_ messages: [Self]?) -> String {
        let recent = (messages ?? []).suffix(8).map(\.context).joined(separator: "\n\n")
        return recent.isEmpty ? "" : "\nEarlier in this conversation:\n\(recent)\n"
    }
}

nonisolated struct DesignSubmission: Codable, Identifiable, Sendable {
    var id: UUID { message.id }
    let baseVersionID: UUID?
    let message: PlanStudioMessage
    let commentIDs: Set<UUID>
    let issues: [DesignIssue]
    let cwd: String
    var comments: [DesignComment]?
}

/// A change queued for one storyboard scene until the user sends it.
nonisolated struct StoryboardRefinement: Identifiable, Equatable, Sendable {
    /// The scene this comment belongs to.
    let id: UUID
    var medium: PlanStoryboardScene.Medium
    var note = ""
}

extension AppState {
    /// Studio conversations stay on the Mac, so saving one leaves the debate's mobile revision alone.
    func appendStudioMessage(_ message: PlanStudioMessage, to chat: WritableKeyPath<CodingPlan, [PlanStudioMessage]?>,
                             room: CodingPlanRoom) throws {
        try updateStudioChat(chat, room: room) { $0 = ($0 ?? []) + [message] }
    }

    func updateStudioChat(_ chat: WritableKeyPath<CodingPlan, [PlanStudioMessage]?>, room: CodingPlanRoom,
                          _ change: (inout [PlanStudioMessage]?) -> Void) throws {
        var plan = room.plan
        change(&plan[keyPath: chat])
        try threadStore.saveCodingPlan(plan, notifying: false)
        room.replacePlanKeepingRevision(plan)
    }
}
