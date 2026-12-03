import Foundation
import RxCodeCore

#if os(macOS)
/// Lifecycle hook that drives proactive Pet reactions and spoken announcements
/// when background chats/tasks finish, ask for approval/input, or fail CI.
@MainActor
final class PetCompanionHook {
    private let pet: PetController

    init(pet: PetController? = nil) { self.pet = pet ?? .shared }

    func receive(_ event: AgentHookEvent, completion: SessionEndPayload?,
                 controller: any HookController, notificationsEnabled: Bool) {
        if event.hook == .threadCompleted, let completion {
            _ = announceCompletion(completion, controller: controller)
            return
        }
        if event.hook == .approvalRequested || event.hook == .questionAsked {
            guard pet.configuration.isEnabled, pet.configuration.proactiveMode != .off else { return }
            let approval = event.hook == .approvalRequested
            if approval, !pet.shouldAnnouncePermission(eventID: event.occurrenceID, sessionID: event.threadID) { return }
            let project = event.fields["project_name"] ?? (approval ? "A thread" : "An agent")
            let action = event.projectID.flatMap { id in event.threadID.map { PetQuickAction.openThread(projectId: id, sessionId: $0) } }
            pet.notifyProactiveEvent(title: approval ? "Approval Needed" : "Question from Agent",
                spokenText: approval ? "\(project) needs your permission to run \(event.fields["tool"] ?? "a tool")."
                                     : "\(project) has a question for you.",
                mood: .curious, status: .listening, action: action)
            return
        }
        guard notificationsEnabled, pet.configuration.isEnabled, pet.configuration.proactiveMode != .off,
              event.hook == .ciCompleted || event.hook == .branchMerged else { return }
        let fields = event.fields
        let project = fields["project_name"] ?? "Project"
        let details = CIFailedPayload(projectId: event.projectID, projectName: project,
            failingWorkflowNames: fields["workflow"].map { [$0] } ?? [], runURL: fields["url"])
        let outcome = fields["outcome"] ?? ""
        if event.hook == .ciCompleted && AppState.isFailureConclusion(outcome) {
            _ = announceFailure(details)
            return
        }
        let merged = event.hook == .branchMerged
        let passed = outcome == "success"
        let title = merged ? "Branch merged" : (passed ? "CI passed" : "CI completed")
        let branch = fields["branch"] ?? project
        let message = merged ? "The pull request for \(branch) in \(project) was merged."
            : "\(fields["workflow"] ?? "CI") finished on \(branch) in \(project) with conclusion \(outcome)."
        pet.notifyProactiveEvent(title: "\(title) · \(project)", spokenText: message,
            mood: merged || passed ? .happy : .curious, status: merged || passed ? .celebrating : .listening,
            action: details.detailsURL.map { .openURL($0) })
    }

    private func announceCompletion(_ payload: SessionEndPayload, controller: any HookController) -> HookOutcome {
        // Ignore internal pet voice threads so the pet does not double-announce its own voice turns.
        if payload.sessionKey.hasPrefix("pet-") || payload.sessionId.hasPrefix("pet-") {
            return .ignored
        }
        guard payload.reason != .cancelled,
              controller.postsCompletionAlert(turnID: payload.deliveryID.flatMap(UUID.init(uuidString:))) else { return .ignored }

        guard pet.configuration.isEnabled, pet.configuration.proactiveMode != .off else {
            return .ignored
        }
        guard payload.turnDidError || (payload.reason == .completed && !payload.hasQueuedFollowups) else { return .ignored }
        if let id = payload.deliveryID {
            guard !pet.announcedCompletionEventIDs.contains(id) else { return .ignored }
            pet.announcedCompletionEventIDs.append(id)
            if pet.announcedCompletionEventIDs.count > 512 { pet.announcedCompletionEventIDs.removeFirst() }
        }

        let sessionTitle = controller.sessionTitle(sessionId: payload.sessionId)
            ?? payload.project.name
        let projectId = payload.project.id
        let sessionId = payload.sessionId

        if payload.turnDidError {
            pet.notifyProactiveEvent(
                title: "\(payload.project.name) · Error",
                spokenText: "Heads up: work in \(payload.project.name) ran into an error on \(sessionTitle).",
                mood: .concerned,
                status: .failed,
                action: .openThread(projectId: projectId, sessionId: sessionId)
            )
            return .proceed
        }

        guard payload.reason == .completed else { return .ignored }
        let fallback = controller.responseNotificationFallback(from: payload.lastAssistantText)
        let rawText = payload.lastAssistantText

        // The active voice assistant receives the original result and owns the summary.
        // Outside voice chat, use the pet's independently configured notification model.
        let generation = pet.muteGeneration
        func deliver(_ detail: String) {
            let concise = detail.trimmingCharacters(in: .whitespacesAndNewlines)
            let spoken = concise.isEmpty
                ? "Finished working on \(sessionTitle) in \(payload.project.name)."
                : "\(payload.project.name) finished \(sessionTitle): \(concise)"
            pet.notifyProactiveEvent(
                title: "\(payload.project.name) · Done",
                spokenText: spoken,
                mood: .happy,
                status: .celebrating,
                action: .openThread(projectId: projectId, sessionId: sessionId),
                allowsSpeech: pet.muteGeneration == generation
            )
        }
        if pet.isVoiceActive {
            deliver(rawText)
        } else {
            Task { @MainActor in
                let aiSummary = await pet.summarizeNotification(rawText, projectID: projectId)
                // Voice chat may have started while the outside-chat summary was running.
                deliver(pet.isVoiceActive ? rawText : (aiSummary ?? fallback))
            }
        }

        return .proceed
    }

    private func announceFailure(_ payload: CIFailedPayload) -> HookOutcome {
        guard pet.configuration.isEnabled, pet.configuration.proactiveMode != .off else {
            return .ignored
        }
        let projName = payload.projectName ?? "Project"
        pet.notifyProactiveEvent(
            title: "CI Failed · \(projName)",
            spokenText: payload.spokenSummary,
            mood: .concerned,
            status: .failed,
            action: payload.detailsURL.map { .openURL($0) }
        )
        return .proceed
    }
}

/// Bridge typed lifecycle callbacks into the shared event catalog.
@MainActor
final class ThreadLifecycleEventHook: Hook {
    let hookID = "builtin.threadLifecycleEvents"
    weak var app: AppState?
    init(app: AppState) { self.app = app }

    func onPermissionAsk(_ payload: PermissionAskPayload, controller: any HookController) async -> HookOutcome {
        publishPrompt(.approvalRequested, occurrenceID: payload.toolUseId, sessionID: payload.sessionId,
                      projectID: payload.projectId, projectName: payload.projectName, tool: payload.toolName)
    }

    func onQuestionAsk(_ payload: QuestionAskPayload, controller: any HookController) async -> HookOutcome {
        publishPrompt(.questionAsked, occurrenceID: payload.toolUseId, sessionID: payload.sessionId,
                      projectID: payload.projectId, projectName: payload.projectName, tool: nil)
    }

    private func publishPrompt(_ hook: AgentHookDefinition, occurrenceID: String, sessionID: String?,
                               projectID: UUID?, projectName: String?, tool: String?) -> HookOutcome {
        guard let app, let registration = app.agentHookCenter.registrationID(named: hook.name) else { return .ignored }
        let fields = ["thread_id": sessionID, "title": sessionID.flatMap { app.hookController.sessionTitle(sessionId: $0) },
                      "project_id": projectID?.uuidString,
                      "project_name": projectName, "tool": tool].compactMapValues { $0 }
        app.publishAgentHook(registration, occurrenceID: occurrenceID, fields: fields,
                             projectID: projectID, threadID: sessionID)
        return .proceed
    }

    func afterSessionEnd(_ payload: SessionEndPayload, controller: any HookController) async -> HookOutcome {
        guard let app, payload.reason == .completed, payload.turnDidError || !payload.hasQueuedFollowups,
              !payload.sessionKey.hasPrefix("pet-"), !payload.sessionId.hasPrefix("pet-"),
              let registration = app.agentHookCenter.registrationID(named: AgentHookDefinition.threadCompleted.name)
        else { return .ignored }
        let threadID = app.resolveCurrentSessionId(payload.sessionKey)
        app.publishAgentHook(registration, occurrenceID: payload.deliveryID ?? UUID().uuidString, fields: [
            "project_id": payload.project.id.uuidString, "project_name": payload.project.name,
            "thread_id": threadID, "title": controller.sessionTitle(sessionId: threadID) ?? "",
            "outcome": payload.turnDidError ? "failed" : "passed",
        ], projectID: payload.project.id, threadID: threadID, completion: payload)
        return .proceed
    }
}
#endif
