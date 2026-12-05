import Foundation
import RxCodeCore
import RxCodeSync

extension AppState {
    func performMobileDebate(_ request: DebateRequest) async throws -> Data {
        let encoder = JSONEncoder()
        switch request {
        case .models:
            return try encoder.encode(codingModelSections)
        case let .create(id, projectID, goal, planner, host, reviewers):
            let goal = goal.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let project = projects.first(where: { $0.id == projectID }), !goal.isEmpty else {
                throw MobileRemoteConfigError.invalidRequest("Choose a project and enter a planning request.")
            }
            if let existing = threadStore.fetch(id: id.uuidString) {
                guard existing.projectId == projectID, existing.threadLabel == ChatSession.codingPlanLabel else {
                    throw MobileRemoteConfigError.invalidRequest("This identifier is already in use.")
                }
                return try encoder.encode(mobileSessionSummary(from: existing.toSummary()))
            }
            guard creatingMobileDebates.insert(id).inserted else {
                throw MobileRemoteConfigError.invalidRequest("This debate is already being created.")
            }
            defer { creatingMobileDebates.remove(id) }
            let catalog = Set(codingModelSections.flatMap(\.models).map(\.key))
            let choices = [planner, host ?? planner] + reviewers.map(\.model)
            guard choices.allSatisfy({ catalog.contains($0.key) }) else {
                throw MobileRemoteConfigError.invalidRequest("A selected model is no longer available on the Mac.")
            }
            let config = CodingPlan.Configuration(planner: planner, hostOverride: host, reviewers: reviewers)
            let worktree = mobilePendingWorktrees.removeValue(forKey: projectID)
            let sessionID: String
            do {
                sessionID = try await startCodingPlan(id: id, goal: goal, source: "", configuration: config,
                    project: project, worktreePath: worktree?.path, worktreeBranch: worktree?.branch, in: nil)
            } catch {
                if mobilePendingWorktrees[projectID] == nil { mobilePendingWorktrees[projectID] = worktree }
                throw error
            }
            guard let summary = mobileSessionSummary(for: sessionID) else {
                throw MobileRemoteConfigError.invalidRequest("The debate could not be opened.")
            }
            return try encoder.encode(summary)
        case let .read(id, revision):
            let room = try mobileDebateRoom(id)
            let plan = room.plan
            let changed = revision != room.revision
            let messages = changed ? plan.contributions.map { mobileDebateMessage($0, in: plan) } : nil
            let versions = changed ? plan.versions.map { DebatePlanVersion(id: $0.id, title: $0.title, markdown: $0.markdown, storyboard: $0.storyboardMarkdown) } : nil
            let step = room.runID == nil ? nil : plan.nextStep
            let speaker = step.map { plan.speaker(for: $0) }
            return try encoder.encode(DebateSnapshot(
                goal: plan.goal, revision: room.revision, messages: messages,
                speaker: speaker?.role, liveText: speaker == nil ? nil : room.liveText,
                error: plan.lastError, approved: plan.approvedVersionID != nil,
                versions: versions, approvedVersionID: plan.approvedVersionID,
                speakerModel: speaker?.model.displayName,
                liveDisplay: step.map { mobileLiveDisplay(for: $0, in: room) },
                liveTools: step == nil || room.liveTurn.toolCalls.isEmpty ? nil : room.liveTurn.toolCalls,
                liveWritesPlan: step?.writesPlan,
                canResume: room.canRunDesign && plan.nextStep != nil && plan.approvedVersionID == nil && !room.isHandingOff,
                canImplement: room.canContinuePlan && plan.nextStep == nil && !room.isHandingOff && !plan.versions.isEmpty,
                planner: plan.configuration.planner,
                implementationThreadIDs: threadStore.implementationThreads(for: plan.id).map(\.id),
                reviewers: room.canEditParticipants ? plan.configuration.reviewers : nil,
                hostOverride: plan.configuration.hostOverride, canEditHost: room.canEditParticipants
            ))
        case let .image(sessionID, imageID):
            let plan = try mobileDebateRoom(sessionID).plan
            let url = CodingPlanImages.directory(for: plan.id).appending(path: "\(imageID.uuidString).jpg")
            return try await Task.detached {
                try JSONEncoder().encode(Data(contentsOf: url))
            }.value
        case let .updateHost(sessionID, host):
            let room = try mobileDebateRoom(sessionID)
            if let host, !codingModelSections.flatMap(\.models).contains(where: { $0.key == host.key }) {
                throw MobileRemoteConfigError.invalidRequest("The selected model is no longer available on the Mac.")
            }
            try updateCodingPlanHost(host, in: room, cwd: try mobileDebateDirectory(sessionID))
            return try encoder.encode(true)
        case let .updateReviewer(sessionID, reviewer):
            let room = try mobileDebateRoom(sessionID)
            guard codingModelSections.flatMap(\.models).contains(where: { $0.key == reviewer.model.key }) else {
                throw MobileRemoteConfigError.invalidRequest("The selected model is no longer available on the Mac.")
            }
            try updateCodingPlanReviewer(reviewer, in: room, cwd: try mobileDebateDirectory(sessionID))
            return try encoder.encode(true)
        case let .message(sessionID, id, text):
            let room = try mobileDebateRoom(sessionID)
            try sendCodingPlanMessage(text, id: id, to: room, cwd: try mobileDebateDirectory(sessionID))
            return try encoder.encode(id)
        case let .stop(sessionID):
            let room = try mobileDebateRoom(sessionID)
            room.stop()
            return try encoder.encode(true)
        case let .resume(sessionID):
            let room = try mobileDebateRoom(sessionID)
            guard room.canRunDesign, room.plan.nextStep != nil, room.plan.approvedVersionID == nil, !room.isHandingOff else {
                throw MobileRemoteConfigError.invalidRequest("This debate has nothing to resume.")
            }
            resumeCodingPlan(room, cwd: try mobileDebateDirectory(sessionID))
            return try encoder.encode(true)
        case let .implement(sessionID, versionID, model, effort):
            return try encoder.encode(try await implementMobileDebate(sessionID, versionID: versionID, model: model, effort: effort))
        }
    }

    /// Runs the desktop Implement flow in a window of its own, so open desktop
    /// windows keep their current thread.
    private func implementMobileDebate(_ sessionID: String, versionID: UUID, model: AgentModel,
                                       effort: String?) async throws -> RxCodeSync.SessionSummary {
        let room = try mobileDebateRoom(sessionID)
        guard room.canContinuePlan, room.plan.nextStep == nil else {
            throw MobileRemoteConfigError.invalidRequest("Wait for the debate to finish before implementing the plan.")
        }
        guard room.plan.versions.contains(where: { $0.id == versionID }) else {
            throw MobileRemoteConfigError.invalidRequest("This plan version is no longer available.")
        }
        guard codingModelSections.flatMap(\.models).contains(where: { $0.key == model.key }) else {
            throw MobileRemoteConfigError.invalidRequest("The selected model is no longer available on the Mac.")
        }
        guard let thread = threadStore.fetch(id: sessionID),
              let project = (projects + [globalChatProject]).first(where: { $0.id == thread.projectId }) else {
            throw MobileRemoteConfigError.invalidRequest("The project is unavailable.")
        }
        let window = WindowState()
        window.selectedProject = project
        window.currentSessionId = sessionID
        guard await implementCodingPlan(room, versionID: versionID, model: model, effort: effort, in: window) != nil,
              let implementationID = window.currentSessionId, implementationID != sessionID,
              let summary = mobileSessionSummary(for: implementationID) else {
            throw MobileRemoteConfigError.invalidRequest("The implementation could not be started.")
        }
        return summary
    }

    private func mobileDebateDirectory(_ sessionID: String) throws -> String {
        guard let thread = threadStore.fetch(id: sessionID),
              let project = (projects + [globalChatProject]).first(where: { $0.id == thread.projectId }) else {
            throw MobileRemoteConfigError.invalidRequest("The project is unavailable.")
        }
        return thread.worktreePath ?? project.path
    }

    /// Mirrors the desktop debate room: plan-writing turns show their briefing and
    /// link to the version, and reviews show commentary plus unapplied suggestions.
    private func mobileDebateMessage(_ message: CodingPlan.Contribution, in plan: CodingPlan) -> DebateMessage {
        let version = message.versionID.flatMap { id in plan.versions.first { $0.id == id } }
        let display: String
        if message.isReview {
            display = Self.mobileReviewMarkdown(CodingPlanReview(message.text), applied: version?.edits ?? [], streaming: false)
        } else if version == nil {
            display = message.isUserMessage ? message.debateText : CodingPlanReview.feedbackMarkdown(message.text)
        } else {
            display = message.briefing.map { CodingPlanReview.feedbackMarkdown($0) } ?? ""
        }
        return DebateMessage(id: message.id, speaker: message.role, model: message.model?.displayName, text: message.debateText,
                             display: display, versionID: version?.id, tools: message.toolCalls)
    }

    private func mobileLiveDisplay(for step: CodingPlan.Step, in room: CodingPlanRoom) -> String {
        if step.writesPlan {
            return room.liveBroadcast.briefing.map { CodingPlanReview.feedbackMarkdown($0, streaming: true) } ?? ""
        }
        if step.proposesEdits {
            let review = CodingPlanReview(room.liveText)
            let applied = review.applying(to: room.plan.versions.last?.markdown ?? "").edits
            return Self.mobileReviewMarkdown(review, applied: applied, streaming: true)
        }
        return CodingPlanReview.feedbackMarkdown(room.liveText, streaming: true)
    }

    static func mobileReviewMarkdown(_ review: CodingPlanReview, applied: [CodingPlanReview.Edit], streaming: Bool) -> String {
        var parts = [CodingPlanReview.feedbackMarkdown(review.commentary, streaming: streaming)]
        // Suggestions without an exact match stay in the debate for the host to consider.
        for edit in review.edits where !applied.contains(where: { $0.original == edit.original && $0.replacement == edit.replacement }) {
            let lines = edit.original.split(separator: "\n", omittingEmptySubsequences: false).map { "- \($0)" }
                + edit.replacement.split(separator: "\n", omittingEmptySubsequences: false).map { "+ \($0)" }
            let body = lines.joined(separator: "\n")
            let longest = body.components(separatedBy: CharacterSet(charactersIn: "`").inverted).map(\.count).max() ?? 0
            let fence = String(repeating: "`", count: max(3, longest + 1))
            parts.append("**Suggested change**\n\(fence)diff\n\(body)\n\(fence)")
        }
        return parts.filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    private func mobileDebateRoom(_ id: String) throws -> CodingPlanRoom {
        guard threadStore.fetch(id: id)?.threadLabel == ChatSession.codingPlanLabel,
              let room = codingPlanRoom(for: id), room.plan.id.uuidString == id else {
            throw MobileRemoteConfigError.invalidRequest("The debate is unavailable.")
        }
        return room
    }
}
