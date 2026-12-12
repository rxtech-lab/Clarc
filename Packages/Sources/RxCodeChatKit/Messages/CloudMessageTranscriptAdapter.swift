import CryptoKit
import Foundation
import RxCodeCore

/// Projection of cloud agent messages into the same `ChatTranscriptListItem` rows used by local agent conversations.
public struct CloudTranscriptProjection: Sendable {
    public let items: [ChatTranscriptListItem]
    public let messageByChatID: [UUID: CloudMessage]
    public let attachmentByPath: [String: CloudMessageAttachment]

    public init(
        items: [ChatTranscriptListItem],
        messageByChatID: [UUID: CloudMessage],
        attachmentByPath: [String: CloudMessageAttachment]
    ) {
        self.items = items
        self.messageByChatID = messageByChatID
        self.attachmentByPath = attachmentByPath
    }
}

public enum CloudMessageTranscriptAdapter {
    public static let attachmentPathPrefix = "cloud-attachment:"

    public static func attachmentPath(for attachmentID: String) -> String {
        attachmentPathPrefix + attachmentID
    }

    public static func attachmentID(from path: String) -> String? {
        guard path.hasPrefix(attachmentPathPrefix) else { return nil }
        let id = String(path.dropFirst(attachmentPathPrefix.count))
        return id.isEmpty ? nil : id
    }

    /// Stable UUID for a cloud message so scroll anchors, tapbacks, and deletion stay consistent across syncs.
    public static func chatMessageID(for message: CloudMessage) -> UUID {
        if message.senderType == "user", let clientID = message.clientMessageId, let uuid = UUID(uuidString: clientID) {
            return uuid
        }
        if let uuid = UUID(uuidString: message.id) {
            return uuid
        }
        return deterministicUUID(for: "cloud-message:" + message.id)
    }

    /// Converts cloud messages into the exact same agent conversation transcript items used by local agents:
    /// bubble grouping, timestamps, tapback badges, reply quotes, photo stacks, file bubbles, show_ui cards, and typing bubble.
    @MainActor
    public static func project(
        messages: [CloudMessage],
        isGroup: Bool,
        cachedAttachmentPath: ((CloudMessageAttachment) -> String?)? = nil,
        showTyping: Bool = false
    ) -> CloudTranscriptProjection {
        let visibleCloud = messages.filter { !$0.isDeleted }
        let byCloudID = Dictionary(visibleCloud.map { ($0.id, $0) }, uniquingKeysWith: { _, newest in newest })

        var messageByChatID: [UUID: CloudMessage] = [:]
        var attachmentByPath: [String: CloudMessageAttachment] = [:]
        var chatMessages: [ChatMessage] = []
        chatMessages.reserveCapacity(visibleCloud.count)

        for cloud in visibleCloud {
            let chatID = chatMessageID(for: cloud)
            messageByChatID[chatID] = cloud

            let role: Role = cloud.senderType == "user" ? .user : .assistant
            let blocks = messageBlocks(for: cloud, byCloudID: byCloudID)

            var chat = ChatMessage(
                id: chatID,
                role: role,
                blocks: blocks,
                timestamp: cloud.createdDate
            )
            // Pending sends are rendered separately. Only committed user messages reach this adapter.
            if role == .user {
                chat.agentHasRead = cloud.agentReadAt != nil
                chat.agentReadAt = cloud.agentReadAt
            }
            chat.attachmentPaths = cloud.attachments.map { attachment in
                let canonical = attachmentPath(for: attachment.id)
                let resolvedPath = cachedAttachmentPath?(attachment) ?? canonical
                attachmentByPath[canonical] = attachment
                attachmentByPath[resolvedPath] = attachment
                return AttachmentInfo(
                    name: attachment.filename,
                    path: resolvedPath,
                    type: attachment.contentType.lowercased().hasPrefix("image/") ? "image" : "file"
                )
            }
            if !chat.blocks.isEmpty || !chat.attachmentPaths.isEmpty {
                chatMessages.append(chat)
            }
        }

        var items = ChatTranscriptListItem.agentItems(for: chatMessages, groupPhotos: true)

        if isGroup {
            for index in items.indices {
                guard case .message(let message) = items[index].kind,
                      message.role == .assistant,
                      let cloud = messageByChatID[message.id] else { continue }
                var layout = items[index].agentLayout ?? AgentBubbleLayout()
                layout.senderName = cloud.senderName.isEmpty ? String(localized: "Agent") : cloud.senderName
                items[index].agentLayout = layout
            }
            items = ChatTranscriptListItem.applyingAgentLayout(items)
        }

        if showTyping {
            items.append(.accessory(.init(
                id: ChatTranscriptListItem.agentTypingAccessoryID,
                kind: .streamingIndicator
            )))
        }

        return CloudTranscriptProjection(
            items: items,
            messageByChatID: messageByChatID,
            attachmentByPath: attachmentByPath
        )
    }

    /// Finds the cloud message ID matching a bubble's text or own message UUID, for attaching `replyToMessageId` / `targetMessageId`.
    public static func findCloudMessageID(
        forText text: String,
        ownMessageID: UUID?,
        messages: [CloudMessage],
        messageByChatID: [UUID: CloudMessage]
    ) -> String? {
        if let ownMessageID, let match = messageByChatID[ownMessageID] {
            return match.id
        }
        let targetKey = AgentMessageMarkup.key(text)
        guard !targetKey.isEmpty else { return nil }
        for cloud in messages.reversed() where !cloud.isDeleted {
            let body = AgentMessageMarkup.parseReply(cloud.text).text
            if AgentMessageMarkup.key(body) == targetKey {
                return cloud.id
            }
            for paragraph in agentMessageParagraphs(body) where AgentMessageMarkup.key(paragraph) == targetKey {
                return cloud.id
            }
        }
        return nil
    }

    private static func messageBlocks(
        for cloud: CloudMessage,
        byCloudID: [String: CloudMessage]
    ) -> [MessageBlock] {
        if let uiPayload = cloud.showUIPayload, JSONUITool.payload(from: uiPayload).spec != nil {
            let toolCall = ToolCall(
                id: cloud.id,
                name: JSONUITool.flowcyName,
                input: uiPayload,
                result: "Shown",
                isError: false
            )
            return [.toolCall(toolCall)]
        }

        let rawText = cloud.text
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        if AgentMessageMarkup.parseTapback(trimmed) != nil || rawText.hasPrefix(AgentMessageMarkup.replyPrefix) {
            return [.text(rawText, id: cloud.id + "-text")]
        }

        if let quote = resolvedReplyQuote(for: cloud, byCloudID: byCloudID) {
            return [.text(AgentMessageMarkup.reply(to: quote, text: rawText), id: cloud.id + "-text")]
        }

        return [.text(rawText, id: cloud.id + "-text")]
    }

    private static func resolvedReplyQuote(
        for cloud: CloudMessage,
        byCloudID: [String: CloudMessage]
    ) -> String? {
        if let explicit = cloud.replyQuote {
            return explicit
        }
        let shouldShowReply = cloud.isExplicitReply || cloud.senderType == "user"
        guard shouldShowReply,
              let targetID = cloud.replyToMessageId,
              let target = byCloudID[targetID],
              !target.isDeleted else { return nil }
        let targetBody = AgentMessageMarkup.parseReply(target.text).text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !targetBody.isEmpty {
            return targetBody
        }
        return target.attachments.first?.filename
    }

    private static func deterministicUUID(for value: String) -> UUID {
        let digest = Array(SHA256.hash(data: Data(value.utf8)))
        var bytes: uuid_t = (
            digest[0], digest[1], digest[2], digest[3],
            digest[4], digest[5], digest[6], digest[7],
            digest[8], digest[9], digest[10], digest[11],
            digest[12], digest[13], digest[14], digest[15]
        )
        bytes.6 = (bytes.6 & 0x0F) | 0x50
        bytes.8 = (bytes.8 & 0x3F) | 0x80
        return UUID(uuid: bytes)
    }
}
