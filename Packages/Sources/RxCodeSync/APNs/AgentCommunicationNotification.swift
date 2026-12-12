#if os(iOS) || os(macOS)
import Foundation
import Intents
#if os(iOS)
import UIKit
#else
import AppKit
#endif
import UserNotifications
import os

private let notificationLogger = Logger(subsystem: "app.rxlab.rxcode", category: "AgentNotification")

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

public extension NotificationAgentAvatar {
    @MainActor
    func applying(to content: UNNotificationContent, agentID: String, conversationID: String) async -> UNNotificationContent {
        #if os(iOS)
        let image = UIImage(data: webP)?.pngData()
        #else
        let image = NSBitmapImageRep(data: webP)?.representation(using: .png, properties: [:])
        #endif
        guard let png = image else {
            notificationLogger.error("Unable to decode notification avatar")
            return content
        }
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
            notificationLogger.error("Unable to apply notification avatar: \(error.localizedDescription, privacy: .private)")
            return content
        }
    }
}
#endif
