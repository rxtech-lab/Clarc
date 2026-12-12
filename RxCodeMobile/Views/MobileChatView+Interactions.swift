import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI
import UIKit

extension MobileChatView {
    func respondToConfirmation(_ confirmation: PendingConfirmationPayload, confirmed: Bool) {
        if confirmed && confirmation.isDestructive {
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
        } else {
            MobileHaptics.buttonTap()
        }
        presentedConfirmation = nil
        Task {
            do {
                try await state.respondToConfirmation(id: confirmation.id, confirmed: confirmed)
            } catch {
                MobileHaptics.connectionError()
                confirmationError = String(localized: "Couldn’t send your decision to your Mac. Tap Review to retry.")
            }
        }
    }

    func respondToPermission(_ confirmation: PendingConfirmationPayload, _ decision: MobilePermissionDecision) async -> Bool {
        do {
            try await state.respondToConfirmation(
                id: confirmation.id, confirmed: decision != .deny, always: decision == .allowAlways
            )
            return true
        } catch {
            MobileHaptics.connectionError()
            confirmationError = String(localized: "Couldn’t send your decision to your Mac. Reconnect and try again.")
            return false
        }
    }

    // MARK: - Replies and tapbacks

    /// Swipe or menu Reply quotes a bubble above the composer; a tapback is
    /// sent to the agent right away.
    var agentConversationActions: AgentConversationActions {
        AgentConversationActions(
            reply: { text in
                MobileHaptics.buttonTap()
                withAnimation(.snappy(duration: 0.2)) { agentReplyQuote = AgentMessageMarkup.quote(text) }
            },
            react: { tapback, text, ownMessageID in
                MobileHaptics.buttonTap()
                let message = AgentMessageMarkup.tapback(tapback, on: text, ownMessageID: ownMessageID)
                Task {
                    if !(await state.sendUserMessage(message, sessionID: sessionID)) {
                        MobileHaptics.connectionError()
                        tapbackError = String(localized: "Your reaction didn’t reach your Mac. Reconnect and try again.")
                    }
                }
            }
        )
    }
}
