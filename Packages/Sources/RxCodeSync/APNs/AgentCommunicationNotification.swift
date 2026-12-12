#if os(iOS)
import Foundation
import Intents
import UIKit
import UserNotifications

public extension AlertPlaintext {
    /// Applies the sender's artwork using the system's communication notification layout.
    @MainActor
    func applyingAgentAvatar(to content: UNNotificationContent) async -> UNNotificationContent {
        guard let agentAvatar, let projectID else { return content }
        let agentID = projectID.uuidString
        return await agentAvatar.applying(to: content, agentID: agentID, conversationID: sessionID ?? agentID)
    }
}

public extension UNNotificationContent {
    @MainActor
    func applyingFlowcyAgentAvatar() async -> UNNotificationContent? {
        guard userInfo["source"] as? String == "flowcy",
              let avatar = userInfo["agentAvatar"] as? [String: String],
              let id = avatar["id"], !id.isEmpty, id.utf8.count <= 128,
              let name = avatar["name"], !name.isEmpty,
              let encodedImage = avatar["webP"], encodedImage.utf8.count <= 1_368,
              let webP = Data(base64Encoded: encodedImage),
              let copy = mutableCopy() as? UNMutableNotificationContent
        else { return nil }
        copy.userInfo["rxcodePreparedNotification"] = true
        return await NotificationAgentAvatar(name: name, webP: webP)
            .applying(to: copy, agentID: id, conversationID: id)
    }
}

private extension NotificationAgentAvatar {
    @MainActor
    func applying(to content: UNNotificationContent, agentID: String, conversationID: String) async -> UNNotificationContent {
        guard let png = UIImage(data: webP)?.pngData() else { return content }
        let sender = INPerson(
            personHandle: INPersonHandle(value: agentID, type: .unknown),
            nameComponents: nil,
            displayName: name,
            image: INImage(imageData: png),
            contactIdentifier: nil,
            customIdentifier: agentID,
            isMe: false,
            suggestionType: .none
        )
        let intent = INSendMessageIntent(
            recipients: nil, outgoingMessageType: .outgoingMessageText, content: content.body,
            speakableGroupName: nil, conversationIdentifier: conversationID,
            serviceName: nil, sender: sender, attachments: nil
        )
        let interaction = INInteraction(intent: intent, response: nil)
        interaction.direction = .incoming
        do {
            try await interaction.donate()
            return try content.updating(from: intent)
        } catch {
            return content
        }
    }
}
#endif
