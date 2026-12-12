import Foundation
import Testing
@testable import RxCodeChatKit
@testable import RxCodeCore

@MainActor
@Suite("Cloud Message Transcript Adapter")
struct CloudMessageTranscriptAdapterTests {
    @Test func groupRunsDistinguishAgentsWithTheSameName() {
        let messages = ["me", "a", "a", "b", "a"].enumerated().map { index, sender in
            CloudMessage(id: "m-\(index)", conversationId: "chat", seq: index + 1,
                         senderType: sender == "me" ? "user" : "agent", senderId: sender,
                         senderName: "Alex", text: "Message \(index)", createdAt: "2026-12-12T00:00:00Z")
        }
        let group = CloudMessageTranscriptAdapter.project(messages: messages, isGroup: true).items
        #expect(group.map { $0.agentLayout?.senderID } == [nil, "a", "a", "b", "a"])
        #expect(group.compactMap { $0.agentLayout?.startsRun } == [true, true, false, true, true])
        #expect(group.compactMap { $0.agentLayout?.endsRun } == [true, false, true, true, true])
        let direct = CloudMessageTranscriptAdapter.project(messages: Array(messages.prefix(3)), isGroup: false)
        #expect(direct.items.allSatisfy { $0.agentLayout?.senderID == nil && $0.agentLayout?.senderName == nil })
    }

    @Test func groupPhotosStayWithTheirSender() {
        let messages = ["a", "a", "b"].enumerated().map { index, sender in
            let image = CloudMessageAttachment(id: "img-\(index)", filename: "pic.png", contentType: "image/png", sizeBytes: 42)
            return CloudMessage(id: "m-\(index)", conversationId: "chat", seq: index + 1,
                                senderType: "agent", senderId: sender, senderName: "Alex", text: "",
                                attachments: [image], createdAt: "2026-12-12T00:00:00Z")
        }
        let rows = CloudMessageTranscriptAdapter.project(messages: messages, isGroup: true).items
        #expect(rows.compactMap { $0.agentLayout?.senderID } == ["a", "b"])
        #expect(rows.first?.groupedPhotos?.count == 2)
        #expect(rows.last?.agentLayout?.startsRun == true)
    }

    @Test(arguments: [false, true])
    func showsLatestReadAndLatestDeliveredOnOutgoingBubbles(isGroup: Bool) throws {
        let messages = (1...4).map { seq in
            CloudMessage(id: "m-\(seq)", conversationId: "chat", seq: seq,
                         senderType: seq == 4 ? "agent" : "user", senderId: "sender", senderName: "Sender",
                         text: "Message \(seq)", createdAt: "2026-12-12T00:00:00Z")
        }
        let read = CloudAgentReadReceipt(messageId: "m-1", seq: 1, readAt: "2026-12-12T00:01:00Z")
        var input = messages
        input[0] = try #require(input[0].applying(read))
        let items = CloudMessageTranscriptAdapter.project(messages: input, isGroup: isGroup).items
        let rows = items.compactMap { item -> ChatMessage? in
            if case .message(let message) = item.kind { return message }
            return nil
        }
        try #require(rows.count == 4)
        #expect(rows.map(\.agentHasRead) == [true, false, false, nil])
        #expect(rows[0].agentReadAt == read.date)
        #expect(items[0].agentLayout?.showsReceipt == true)
        #expect(items[1].agentLayout?.showsReceipt == false)
        #expect(items[2].agentLayout?.showsReceipt == true)
    }

    @Test func foldsTapbacksRendersRepliesAndFiltersDeletedMessages() {
        let m1 = CloudMessage(
            id: "11111111-1111-1111-1111-111111111111",
            conversationId: "conv-1",
            seq: 1,
            senderType: "user",
            senderId: "user-1",
            senderName: "You",
            text: "Ship the release?",
            createdAt: "2026-12-12T00:00:00Z"
        )
        let m2 = CloudMessage(
            id: "22222222-2222-2222-2222-222222222222",
            conversationId: "conv-1",
            seq: 2,
            senderType: "agent",
            senderId: "agent-1",
            senderName: "Nova",
            text: "[Tapback] Liked “Ship the release?”",
            createdAt: "2026-12-12T00:00:05Z"
        )
        let m3 = CloudMessage(
            id: "33333333-3333-3333-3333-333333333333",
            conversationId: "conv-1",
            seq: 3,
            senderType: "agent",
            senderId: "agent-1",
            senderName: "Nova",
            text: "On it!",
            createdAt: "2026-12-12T00:00:06Z",
            replyToMessageId: m1.id,
            metadata: ["explicitReply": .bool(true), "replyQuote": .string("Ship the release?")]
        )
        let m4 = CloudMessage(
            id: "44444444-4444-4444-4444-444444444444",
            conversationId: "conv-1",
            seq: 4,
            senderType: "user",
            senderId: "user-1",
            senderName: "You",
            text: "",
            createdAt: "2026-12-12T00:00:07Z",
            metadata: ["deleted": .bool(true)]
        )

        let projection = CloudMessageTranscriptAdapter.project(
            messages: [m1, m2, m3, m4],
            isGroup: false,
            showTyping: true
        )

        // m1 + m3 + typing accessory (m2 folded into m1's reaction, m4 filtered out)
        #expect(projection.items.count == 3)
        if case .message(let first) = projection.items[0].kind {
            #expect(first.role == .user)
            let reactions = projection.items[0].agentLayout?.reactions[AgentMessageMarkup.key("Ship the release?")]
            #expect(reactions?.agent == .like)
        } else {
            Issue.record("Expected first item to be user message")
        }
        if case .message(let reply) = projection.items[1].kind {
            #expect(reply.role == .assistant)
            let parsed = AgentMessageMarkup.parseReply(reply.content)
            #expect(parsed.quote == "Ship the release?")
            #expect(parsed.text == "On it!")
        } else {
            Issue.record("Expected second item to be agent reply")
        }
        if case .accessory(let accessory) = projection.items[2].kind {
            #expect(accessory.id == ChatTranscriptListItem.agentTypingAccessoryID)
        } else {
            Issue.record("Expected third item to be typing accessory")
        }
    }

    @Test func mapsShowUIMessagesToJSONUIToolCallsAndSplitsGroupSenders() {
        let uiMessage = CloudMessage(
            id: "55555555-5555-5555-5555-555555555555",
            conversationId: "group-1",
            seq: 1,
            senderType: "agent",
            senderId: "agent-a",
            senderName: "Alice",
            text: "Build summary",
            createdAt: "2026-12-12T00:00:00Z",
            metadata: [
                "deliveryTool": .string("show_ui"),
                "ui": .object([
                    "title": .string("Build Summary"),
                    "presentation": .string("mini_app"),
                    "spec": .object([
                        "root": .string("root"),
                        "elements": .object([
                            "root": .object([
                                "type": .string("Text"),
                                "props": .object(["text": .string("All green")]),
                            ]),
                        ]),
                    ]),
                ]),
            ]
        )
        let secondAgent = CloudMessage(
            id: "66666666-6666-6666-6666-666666666666",
            conversationId: "group-1",
            seq: 2,
            senderType: "agent",
            senderId: "agent-b",
            senderName: "Bob",
            text: "Looks good!",
            createdAt: "2026-12-12T00:00:10Z"
        )

        let projection = CloudMessageTranscriptAdapter.project(
            messages: [uiMessage, secondAgent],
            isGroup: true
        )

        #expect(projection.items.count == 2)
        if case .message(let first) = projection.items[0].kind {
            #expect(first.toolCalls.count == 1)
            #expect(JSONUITool.matches(first.toolCalls[0]))
            #expect(projection.items[0].agentLayout?.senderName == "Alice")
            #expect(projection.items[0].agentLayout?.startsRun == true)
            #expect(projection.items[0].agentLayout?.endsRun == true)
        } else {
            Issue.record("Expected show_ui message")
        }
        #expect(projection.items[1].agentLayout?.senderName == "Bob")
        #expect(projection.items[1].agentLayout?.startsRun == true)
    }
}
