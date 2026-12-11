import Foundation
import RxCodeCore
import Testing
@testable import RxCodeChatKit

@Suite("Agent conversation messaging tools")
@MainActor
struct AgentConversationProjectionTests {
    private func send(_ text: String, id: String = UUID().uuidString, replyTo: String? = nil) -> MessageBlock {
        var input: [String: JSONValue] = ["text": .string(text)]
        if let replyTo { input["reply_to"] = .string(replyTo) }
        return .toolCall(ToolCall(id: id, name: "mcp__rxcode-ide__ide__agent_send_text", input: input, result: "Sent."))
    }

    private func sendImage(_ name: String, transfer: AgentFileTransfer? = nil) -> MessageBlock {
        let file = AgentSentFile(kind: "image", name: name, file: "/tmp/agent-files/\(name)", transfer: transfer)
        return .toolCall(ToolCall(id: UUID().uuidString, name: "ide__agent_send_image", result: file.encoded()))
    }

    private func texts(_ items: [ChatTranscriptListItem]) -> [String] {
        items.compactMap { item in
            guard case .message(let message) = item.kind, message.role == .assistant else { return nil }
            return agentTextParagraphs(of: message).joined(separator: " | ")
        }
    }

    @Test("only messaging calls reach the user, one bubble per text call")
    func textCallsAreBubbles() {
        let user = ChatMessage(role: .user, content: "Status?")
        let reply = ChatMessage(role: .assistant, blocks: [
            .text("Let me check the build first."),
            send("Build passed.\n\nAll green."),
            .toolCall(ToolCall(id: "b", name: "Bash", input: [:], result: "ok")),
            send("Deploying now."),
        ])
        let items = ChatTranscriptListItem.items(for: [user, reply], agentConversation: true)
        #expect(texts(items) == ["Build passed.\nAll green. | Deploying now."])
        guard case .message(let shown) = items.last?.kind else { Issue.record("missing reply"); return }
        #expect(shown.blocks.count == 2)
        #expect(shown.blocks.allSatisfy { $0.toolCall == nil })
    }

    @Test("failed or unfinished calls show nothing")
    func failedCallsAreHidden() {
        let failed = ToolCall(id: "f", name: "ide__agent_send_text", input: ["text": .string("Oops")], result: "bad", isError: true)
        let pending = ToolCall(id: "p", name: "ide__agent_send_text")
        let reply = ChatMessage(role: .assistant, blocks: [.toolCall(failed), .toolCall(pending)])
        let items = ChatTranscriptListItem.items(for: [ChatMessage(role: .user, content: "Hi"), reply], agentConversation: true)
        #expect(texts(items).isEmpty)
    }

    @Test("plain text of older turns stays visible until the tools are used")
    func legacyTurnsKeepText() {
        let messages = [
            ChatMessage(role: .user, content: "Hi"),
            ChatMessage(role: .assistant, content: "Hello from before"),
            ChatMessage(role: .user, content: "Status?"),
            ChatMessage(role: .assistant, blocks: [.text("private notes"), send("All good.")]),
            ChatMessage(role: .user, content: "Thanks"),
            ChatMessage(role: .assistant, content: "Handled quietly"),
        ]
        let items = ChatTranscriptListItem.items(for: messages, agentConversation: true)
        #expect(texts(items) == ["Hello from before", "All good."])
    }

    @Test("relayed photo messages and captions appear after explicit messaging starts")
    func relayedPhotosAfterMessagingTools() {
        let photo = AgentPhotoReference(ticket: "photo", key: Data(repeating: 1, count: 32),
                                        filename: "Photo.webp", size: 10, expiresAt: .distantFuture)
        let messages = [
            ChatMessage(role: .assistant, blocks: [send("Here are the photos.")], isResponseComplete: true),
            ChatMessage(role: .assistant, content: "A caption", isResponseComplete: true, agentPhoto: photo),
            ChatMessage(role: .assistant, isResponseComplete: true, agentPhoto: photo),
        ]
        let items = ChatTranscriptListItem.items(for: messages, agentConversation: true)
        #expect(items.count == 3)
        #expect(texts(items) == ["Here are the photos.", "A caption", ""])
        guard case .message(let shown) = items.last?.kind else {
            Issue.record("Missing photo without a caption")
            return
        }
        #expect(shown.agentPhoto == photo)
    }

    @Test("a streaming turn hides its plain text")
    func streamingTurnHidesText() {
        let messages = [
            ChatMessage(role: .user, content: "Hi"),
            ChatMessage(role: .assistant, content: "Thinking…", isStreaming: true),
        ]
        #expect(texts(ChatTranscriptListItem.items(for: messages, agentConversation: true)).isEmpty)
    }

    @Test("a reply_to quote shows as a quoted reply")
    func replyQuote() {
        let user = ChatMessage(role: .user, content: "Can you ship it?")
        let reply = ChatMessage(role: .assistant, blocks: [send("Shipping now.", replyTo: "Can you ship it?")])
        let projected = AgentConversationProjection.visibleMessage(reply)
        let parsed = AgentMessageMarkup.parseReply(projected.content)
        #expect(parsed.quote == "Can you ship it?")
        #expect(parsed.text == "Shipping now.")
        #expect(texts(ChatTranscriptListItem.items(for: [user, reply], agentConversation: true)) == ["Shipping now."])
    }

    @Test("a tapback call reacts to the user's message")
    func tapbackCall() {
        let user = ChatMessage(role: .user, content: "Ship   it\nnow")
        let tapback = ToolCall(id: "t", name: "mcp__rxcode-ide__ide__agent_tapback",
                               input: ["reaction": .string("love"), "message": .string("Ship it now")], result: "Reacted.")
        let reply = ChatMessage(role: .assistant, blocks: [send("On it."), .toolCall(tapback)])
        let items = ChatTranscriptListItem.items(for: [user, reply], agentConversation: true)
        #expect(items.count == 2)
        #expect(items.first?.agentLayout?.reactions[AgentMessageMarkup.key(user.content)]?.agent == .love)
        #expect(texts(items) == ["On it."])
    }

    @Test("a tapback alone leaves only the reaction")
    func tapbackOnly() {
        let user = ChatMessage(role: .user, content: "Thanks!")
        let tapback = ToolCall(id: "t", name: "ide__agent_tapback",
                               input: ["reaction": .string("like"), "message": .string("Thanks!")], result: "Reacted.")
        let reply = ChatMessage(role: .assistant, blocks: [.text("noted"), .toolCall(tapback)])
        let items = ChatTranscriptListItem.items(for: [user, reply], agentConversation: true)
        #expect(items.count == 1)
        #expect(items.first?.agentLayout?.reactions[AgentMessageMarkup.key(user.content)]?.agent == .like)
    }

    @Test("sent files become attachments with their phone copy")
    func sentFiles() throws {
        let transfer = AgentFileTransfer(ticket: String(repeating: "a", count: 64), key: Data(repeating: 1, count: 32),
                                         size: 10, filename: "chart.webp", expiresAt: Date(timeIntervalSince1970: 2_000_000_000))
        let image = AgentSentFile(kind: "image", name: "chart.png", file: "/tmp/agent-files/1/chart.png", transfer: transfer)
        let file = AgentSentFile(kind: "file", name: "report.pdf", file: "/tmp/agent-files/2/report.pdf")
        // Codex can keep the MCP envelope around the result.
        let envelope = ["content": [["type": "text", "text": file.encoded()]]]
        let wrapped = try #require(String(data: JSONSerialization.data(withJSONObject: envelope), encoding: .utf8))
        let reply = ChatMessage(role: .assistant, blocks: [
            .toolCall(ToolCall(id: "i", name: "ide__agent_send_image", input: ["path": .string("chart.png")], result: image.encoded())),
            .toolCall(ToolCall(id: "f", name: "ide__agent_send_attachment", input: ["path": .string("report.pdf")], result: wrapped)),
        ])
        let projected = AgentConversationProjection.visibleMessage(reply)
        #expect(projected.attachmentPaths.map(\.path) == [image.file, file.file])
        #expect(projected.attachmentPaths.map(\.isImage) == [true, false])
        #expect(projected.attachmentPaths.first?.transfer == transfer)
        #expect(projected.localChatImagePaths == [image.file])
        let decoded = try #require(AgentSentFile.decode(image.encoded()))
        #expect(decoded == image)
    }

    @Test("an image call with several photos becomes one attachment per photo, in order, with sizes")
    func sentImageAlbum() throws {
        let transfer = AgentFileTransfer(ticket: String(repeating: "b", count: 64), key: Data(repeating: 2, count: 32),
                                         size: 10, filename: "b.webp", expiresAt: nil)
        let files = [
            AgentSentFile(kind: "image", name: "a.png", file: "/tmp/agent-files/1/a.png", width: 1600, height: 900),
            AgentSentFile(kind: "image", name: "b.png", file: "/tmp/agent-files/2/b.png", transfer: transfer, width: 900, height: 1600),
            AgentSentFile(kind: "image", name: "c.png", file: "/tmp/agent-files/3/c.png"),
        ]
        let combined = try #require(AgentSentFile.combined(files))
        // Older readers see the first photo at the top level.
        #expect(combined.file == files[0].file)
        let reply = ChatMessage(role: .assistant, blocks: [
            .toolCall(ToolCall(id: "i", name: "ide__agent_send_image",
                               input: ["paths": .array(files.map { .string($0.name) })], result: combined.encoded())),
        ])
        let projected = AgentConversationProjection.visibleMessage(reply)
        #expect(projected.attachmentPaths.map(\.path) == files.map(\.file))
        #expect(projected.attachmentPaths.map(\.imageOrientation) == [.landscape, .portrait, nil])
        #expect(projected.attachmentPaths[1].transfer == transfer)
        #expect(AgentMessagingTool.sentFiles(of: reply.blocks[0].toolCall!).count == 3)
        // A single file encodes without the album list.
        #expect(AgentSentFile.combined([files[0]])?.images == nil)
    }

    @Test("photo cards have one fixed size per orientation")
    func photoCardSizes() {
        let landscape = AgentImageMetrics.cardSize(.landscape)
        let portrait = AgentImageMetrics.cardSize(.portrait)
        #expect(landscape.width > landscape.height)
        #expect(portrait.height > portrait.width)
        #expect(ImageOrientation(width: 100, height: 100) == .landscape)
        let stack = AgentImageMetrics.stackSize([.landscape, .portrait])
        #expect(stack.width >= landscape.width && stack.height >= portrait.height)
    }

    @Test("a reply stacks photos across text rows and keeps each photo's source and reaction")
    func stacksPhotosAcrossText() throws {
        let before = ChatMessage(role: .assistant, blocks: [send("Here are the screenshots.")])
        let first = ChatMessage(role: .assistant, blocks: [sendImage("home.png")])
        let caption = ChatMessage(role: .assistant, blocks: [send("The settings view is below.")])
        let transfer = AgentFileTransfer(ticket: String(repeating: "a", count: 64), key: Data(repeating: 1, count: 32),
                                         size: 10, filename: "settings.webp", expiresAt: nil)
        let second = ChatMessage(role: .assistant, blocks: [sendImage("settings.png", transfer: transfer)])
        let third = ChatMessage(role: .assistant, blocks: [sendImage("profile.png"), send("The profile also passed.")],
                                isResponseComplete: true)
        let reaction = ChatMessage(role: .user, content: AgentMessageMarkup.tapback(.like, on: second.imageQuote(at: 0)))
        let messages = [before, first, caption, second, third, reaction]
        let items = ChatTranscriptListItem.items(for: messages, agentConversation: true)

        #expect(items.map(\.id) == [before, first, caption, third].map { ChatTranscriptListItem.message($0).id })
        let stack = try #require(items.first { $0.id == ChatTranscriptListItem.message(first).id })
        #expect(stack.groupedPhotos?.map(\.attachment.name) == ["home.png", "settings.png", "profile.png"])
        #expect(stack.imageSourceMessages.map(\.id) == [first.id, second.id, third.id])
        let secondPhoto = try #require(stack.groupedPhotos?.first { $0.message.id == second.id })
        #expect(secondPhoto.attachment.transfer == transfer)
        #expect(secondPhoto.quote == second.imageQuote(at: 0))
        #expect(stack.agentLayout?.reactions[second.imageQuote(at: 0)]?.user == .like)
        #expect(items.last?.groupedPhotos == [])
        #expect(ChatTranscriptListItem.agentReplyTexts(in: messages, since: .distantPast) ==
                ["Here are the screenshots.", "The settings view is below.", "The profile also passed."])
    }

    @Test("a completed response or a user message bounds photo grouping")
    func keepsPhotosInTheirResponse() {
        let first = ChatMessage(role: .assistant, blocks: [sendImage("one.png")])
        let hiddenCompletion = ChatMessage(role: .assistant, content: "Private text", isResponseComplete: true)
        let second = ChatMessage(role: .assistant, blocks: [sendImage("two.png")])
        let user = ChatMessage(role: .user, content: "Send the next photo.")
        let third = ChatMessage(role: .assistant, blocks: [sendImage("three.png")], isStreaming: true)
        let items = ChatTranscriptListItem.items(for: [first, hiddenCompletion, second, user, third], agentConversation: true)
        #expect(items.count == 4)
        #expect(items.allSatisfy { $0.groupedPhotos == nil })
    }

    @Test("tool names are recognized however the runtime prefixed them")
    func toolNames() {
        #expect(AgentMessagingTool.kind(of: ToolCall(id: "1", name: "mcp__rxcode-ide__ide__agent_send_text")) == .text)
        #expect(AgentMessagingTool.kind(of: ToolCall(id: "2", name: "ide__agent_send_image")) == .image)
        let codex = ToolCall(id: "3", name: "mcpToolCall", input: [
            "server": .string("rxcode-ide"), "tool": .string("ide__agent_send_text"),
            "arguments": .object(["text": .string("Hi")]),
        ])
        #expect(AgentMessagingTool.kind(of: codex) == .text)
        #expect(AgentMessagingTool.text(of: codex) == "Hi")
        #expect(AgentMessagingTool.kind(of: ToolCall(id: "4", name: "Bash")) == nil)
    }

    @Test("main agents get the messaging tools; helpers and teammate threads don't")
    func toolAvailability() {
        let conversation = IDEToolRegistry.agentHubTools(isConversation: true, notifiesPhone: false, computerUse: nil, role: .mainAgent)
        #expect(AgentMessagingTool.names.isSubset(of: Set(conversation.map(\.name))))
        let teammate = IDEToolRegistry.agentHubTools(isConversation: true, notifiesPhone: false, computerUse: nil, role: .mainAgent, chatsWithUser: false)
        #expect(AgentMessagingTool.names.isDisjoint(with: Set(teammate.map(\.name))))
        for name in AgentMessagingTool.names {
            #expect(AgentToolRoles.denial(of: name, role: .mainAgent) == nil)
            #expect(AgentToolRoles.denial(of: name, role: .helper) != nil)
            #expect(AgentToolRoles.denial(of: name, role: .teammate) != nil)
            #expect(IDEToolRegistry.agentHubToolNames.contains(name))
        }
    }
}
