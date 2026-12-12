import Foundation
import RxCodeCore

/// Run last so other stop hooks can finish using the thread's scratch files.
@MainActor
final class ThreadCleanupHook: Hook {
    let hookID = "builtin.clearThreadTemporaryFiles"

    func afterSessionEnd(_ payload: SessionEndPayload, controller: any HookController) async -> HookOutcome {
        guard payload.reason == .completed, !payload.turnDidError, !payload.hasQueuedFollowups,
              let deliveryID = payload.deliveryID, let turnID = UUID(uuidString: deliveryID) else { return .ignored }
        let profiles = await controller.enabledHookProfiles(projectId: payload.project.id, trigger: .afterSessionStop)
        guard let hook = profiles.first(where: { $0.action == .clearThreadTemporaryFiles }),
              let result = await controller.clearThreadTemporaryFiles(sessionKey: payload.sessionKey, turnID: turnID)
        else { return .ignored }

        let card = controller.insertCard(
            sessionKey: payload.sessionKey,
            toolName: AppState.hookToolName(for: hook),
            input: ["name": .string(hook.name), "trigger": .string(hook.trigger.displayName)]
        )
        let failed = result.skipped > 0
        let folders = result.moved == 1 ? "scratch folder" : "scratch folders"
        var message = "Moved \(result.moved) \(folders) to Trash."
        if failed { message += " Skipped \(result.skipped) because they changed, are busy, or could not be moved." }
        controller.completeCard(card, sessionKey: payload.sessionKey, result: message, isError: failed)
        return HookOutcome(control: .proceed, isError: failed)
    }
}
