import Foundation
import RxCodeCore
import Testing
@testable import RxCodeChatKit

@Suite("Agent conversation bubbles")
@MainActor
struct AgentConversationBubbleTests {
    @Test("Agent replies keep content and links in a plain text layout")
    func conversationText() throws {
        let markdown = """
        ## Status

        - **Build passed**
        - [View logs](https://example.com)

        | Check | Result |
        | --- | --- |
        | Tests | Passed |
        """
        let reply = try #require(MarkdownContentView.conversationText(from: markdown))
        #expect(String(reply.characters) == "Status\nBuild passed\nView logs\nCheck · Result\nTests · Passed")
        #expect(reply.runs.compactMap(\.link) == [URL(string: "https://example.com")])
        #expect(reply.runs.allSatisfy { $0.inlinePresentationIntent == nil && $0.presentationIntent == nil })
        #expect(MarkdownContentView.conversationText(from: "![Preview](file:///tmp/preview.png)") == nil)
    }

    @Test("Composer arrows recall sent text and restore the draft")
    func composerMessageHistory() {
        let newest = "First line\nSecond line"
        let history = ComposerMessageHistory.agentMessages(in: [
            ChatMessage(role: .user, content: "Earlier message"),
            ChatMessage(role: .assistant, content: "Agent response"),
            ChatMessage(role: .user, content: AgentMessageMarkup.reply(to: "Agent response", text: newest)),
            ChatMessage(role: .user, content: AgentMessageMarkup.tapback(.like, on: "Agent response")),
            ChatMessage(role: .user, content: "[RxCode event] Something you follow happened:\nEvent details")
        ])
        var navigation = ComposerMessageHistory()
        #expect(navigation.next(in: history) == nil)
        #expect(navigation.previous(in: history, currentText: "Unsent draft") == newest)
        #expect(navigation.previous(in: history, currentText: newest) == "Earlier message")
        #expect(navigation.previous(in: history, currentText: "Earlier message") == "Earlier message")
        #expect(navigation.next(in: history) == newest)
        #expect(navigation.next(in: history) == "Unsent draft")
        #expect(navigation.next(in: history) == nil)
    }

    @Test("Agent chat hides the checklist pause footer and keeps the actual question")
    func waitingFooter() {
        let footer = TodoContinuation.waitingMessage
        let question = "Should I open the PR?"
        let messages = [
            ChatMessage(role: .assistant, content: question + "\n\n" + footer),
            ChatMessage(role: .assistant, blocks: [.text(question), .text(footer)]),
            ChatMessage(role: .assistant, content: footer),
            ChatMessage(role: .user, content: footer),
            ChatMessage(role: .assistant, content: "The status says " + footer),
            ChatMessage(role: .assistant, content: "```\n" + footer + "\n```"),
        ]
        func renderedText(agentChat: Bool) -> [String] {
            ChatTranscriptListItem.items(for: messages, agentConversation: agentChat).compactMap {
                guard case .message(let message) = $0.kind else { return nil }
                return message.content
            }
        }
        #expect(renderedText(agentChat: true) == [question, question, footer, messages[4].content, messages[5].content])
        #expect(renderedText(agentChat: false) == messages.map(\.content))
    }

    @Test("Saved internal reports and silent replies stay out of agent chat")
    func internalReports() {
        let question = "[Helper update] what does that mean?"
        let messages = [
            ChatMessage(role: .user, content: "[Helper update] \"Build\" (job_id: \(UUID().uuidString))\nCompiling."),
            ChatMessage(role: .user, content: question),
            ChatMessage(role: .assistant, content: AgentPromptBuilder.noReply),
            ChatMessage(role: .assistant, content: "The build passed.")
        ]
        let visible = ChatTranscriptListItem.items(for: messages, agentConversation: true)
        #expect(visible.compactMap { row in
            if case .message(let message) = row.kind { return message.content }
            return nil
        } == [question, "The build passed."])
    }

    @Test("a reply splits into one bubble per paragraph, keeping code fences whole")
    func paragraphs() {
        let text = "Done!\n\nThe build passed.\nAll 12 tests green.\n\n```swift\nlet a = 1\n\nlet b = 2\n```\n\n\nAnything else?"
        #expect(agentMessageParagraphs(text) == [
            "Done!",
            "The build passed.\nAll 12 tests green.",
            "```swift\nlet a = 1\n\nlet b = 2\n```",
            "Anything else?",
        ])
        #expect(agentMessageParagraphs("  \n\n ").isEmpty)
    }

    @Test("Reply notifications use each visible bubble's original text in order")
    func replyNotificationTexts() {
        let start = Date()
        let first = "**Done.** The [report](https://example.com) is ready."
        let second = "```swift\nlet a = 1\n\nlet b = 2\n```"
        let third = "I can send it now."
        let messages = [
            ChatMessage(role: .assistant, content: "An earlier reply", timestamp: start.addingTimeInterval(-10)),
            ChatMessage(role: .user, content: "Ship it", timestamp: start.addingTimeInterval(-1)),
            ChatMessage(role: .assistant, content: AgentMessageMarkup.tapback(.like, on: "Ship it") + "\n\n" +
                AgentMessageMarkup.reply(to: "Ship it", text: first + "\n\n" + second), timestamp: start),
            ChatMessage(role: .user, content: "One more thing", timestamp: start),
            ChatMessage(role: .assistant, blocks: [.text(third), .text(TodoContinuation.waitingMessage)], timestamp: start),
            ChatMessage(role: .assistant, content: AgentPromptBuilder.noReply, timestamp: start),
            ChatMessage(role: .assistant, content: "An error", timestamp: start, isError: true)
        ]
        #expect(ChatTranscriptListItem.agentReplyTexts(in: messages, since: start) == [first, second, third])
    }

    @Test("A streaming reply becomes eligible one sent message at a time")
    func streamingReplyNotifications() {
        let user = ChatMessage(role: .user, content: "Ship it")
        var reply = ChatMessage(role: .assistant, content: "Thinking out loud", isStreaming: true)
        func completedTexts() -> [String] {
            ChatTranscriptListItem.completedAgentReplies(in: [user, reply], since: user.timestamp).flatMap(\.texts)
        }

        // Plain text of a streaming turn is private.
        #expect(completedTexts().isEmpty)
        reply.appendToolCall(ToolCall(id: "1", name: "ide__agent_send_text"))
        #expect(completedTexts().isEmpty)
        reply.blocks[1].toolCall?.input = ["text": .string("**Done.**")]
        #expect(completedTexts() == ["**Done.**"])
        reply.appendToolCall(ToolCall(id: "2", name: "ide__agent_send_text", input: ["text": .string("```swift\nlet a = 1\n\nlet b = 2\n```")]))
        #expect(completedTexts() == ["**Done.**", "```swift\nlet a = 1\n\nlet b = 2\n```"])
        reply.isStreaming = false
        // Once the turn used the tools, its plain text stays private.
        #expect(completedTexts() == ["**Done.**", "```swift\nlet a = 1\n\nlet b = 2\n```"])
    }

    @Test("runs from one sender stack, and a long pause shows the time again")
    func layout() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let messages = [
            ChatMessage(role: .user, content: "Hi", timestamp: start),
            ChatMessage(role: .assistant, content: "Hey!", timestamp: start.addingTimeInterval(5)),
            ChatMessage(role: .assistant, content: "What's up?", timestamp: start.addingTimeInterval(6)),
            ChatMessage(role: .assistant, content: "Later", timestamp: start.addingTimeInterval(7200)),
        ]
        let items = ChatTranscriptListItem.items(for: messages, agentConversation: true)
        let layouts = try items.map { try #require($0.agentLayout) }
        #expect(layouts == [
            AgentBubbleLayout(startsRun: true, endsRun: true, timestamp: start),
            AgentBubbleLayout(startsRun: true, endsRun: false, timestamp: nil),
            AgentBubbleLayout(startsRun: false, endsRun: true, timestamp: nil),
            AgentBubbleLayout(startsRun: true, endsRun: true, timestamp: start.addingTimeInterval(7200)),
        ])
        #expect(ChatTranscriptListItem.items(for: messages).allSatisfy { $0.agentLayout == nil })
    }

    @Test("read receipts preserve their first acknowledgement time across serialization")
    func readTime() throws {
        let sent = Date(timeIntervalSince1970: 1_800_000_000)
        let read = sent.addingTimeInterval(120)
        var message = ChatMessage(role: .user, content: "Hello", timestamp: sent)
        message.agentHasRead = false
        message.markAgentRead(at: read)
        message.markAgentRead(at: read.addingTimeInterval(60))
        let restored = try JSONDecoder().decode(ChatMessage.self, from: JSONEncoder().encode(message))
        #expect(restored.agentHasRead == true)
        #expect(restored.agentReadAt == read)
    }

    @Test("read and delivered receipts follow the latest outgoing messages")
    func groupedReceipts() {
        var first = ChatMessage(role: .user, content: "First")
        first.agentHasRead = true
        var next = ChatMessage(role: .user, content: "Next")
        next.agentHasRead = false
        let reply = ChatMessage(role: .assistant, content: "Working on it")

        func visibleReceiptIDs() -> [UUID] {
            ChatTranscriptListItem.items(for: [first, reply, next], agentConversation: true).compactMap {
                guard case .message(let message) = $0.kind, message.agentHasRead != nil,
                      $0.agentLayout?.showsReceipt == true else { return nil }
                return message.id
            }
        }
        #expect(visibleReceiptIDs() == [first.id, next.id])
        next.agentHasRead = true
        #expect(visibleReceiptIDs() == [next.id])
    }

    @Test("layout spans settled and live rows and skips accessories")
    func combinedLayout() {
        let now = Date()
        let settled = ChatTranscriptListItem.items(
            for: [ChatMessage(role: .assistant, content: "One", timestamp: now)], agentConversation: true
        )
        let send = ToolCall(id: "two", name: "ide__agent_send_text", input: ["text": .string("Two")], result: "Sent.")
        let live = ChatTranscriptListItem.items(
            for: [ChatMessage(role: .assistant, blocks: [.toolCall(send)], isStreaming: true, timestamp: now.addingTimeInterval(1))],
            agentConversation: true
        )
        let accessory = ChatTranscriptListItem.accessory(.init(id: "top", kind: .topPadding))
        let combined = ChatTranscriptListItem.applyingAgentLayout([accessory] + settled + live)
        #expect(combined[0].agentLayout == nil)
        #expect(combined[1].agentLayout?.endsRun == false)
        #expect(combined[2].agentLayout?.startsRun == false)
        #expect(combined[2].agentLayout?.timestamp == nil)
    }

    @Test("typing shows only while a messaging call is on its way to a bubble")
    func typing() {
        let user = ChatMessage(role: .user, content: "Hi")
        #expect(!ChatTranscriptListItem.agentShowsTyping(messages: [user], isStreaming: false))
        #expect(!ChatTranscriptListItem.agentShowsTyping(messages: [user], isStreaming: true))
        let tool = ChatMessage(role: .assistant, blocks: [.toolCall(ToolCall(id: "t", name: "Bash", input: [:]))], isStreaming: true)
        #expect(!ChatTranscriptListItem.agentShowsTyping(messages: [user, tool], isStreaming: true))
        let text = ChatMessage(role: .assistant, content: "Hello", isStreaming: true)
        #expect(!ChatTranscriptListItem.agentShowsTyping(messages: [user, text], isStreaming: true))

        let sendName = "mcp__rxcode-ide__ide__agent_send_text"
        var sending = ChatMessage(role: .assistant, blocks: [.toolCall(ToolCall(id: "s", name: sendName))], isStreaming: true)
        #expect(ChatTranscriptListItem.agentShowsTyping(messages: [user, sending], isStreaming: true))
        #expect(!ChatTranscriptListItem.agentShowsTyping(messages: [user, sending], isStreaming: false))
        // Once the text has arrived the bubble shows, so the dots go away.
        sending.blocks[0].toolCall?.input = ["text": .string("On it")]
        #expect(!ChatTranscriptListItem.agentShowsTyping(messages: [user, sending], isStreaming: true))

        let image = ToolCall(id: "i", name: "mcp__rxcode-ide__ide__agent_send_image", input: ["path": .string("/tmp/a.png")])
        var uploading = ChatMessage(role: .assistant, blocks: [.toolCall(image)], isStreaming: true)
        #expect(ChatTranscriptListItem.agentShowsTyping(messages: [user, uploading], isStreaming: true))
        uploading.setToolResult(id: "i", result: AgentSentFile(kind: "image", name: "a.png", file: "/tmp/a.png").encoded(), isError: false)
        #expect(!ChatTranscriptListItem.agentShowsTyping(messages: [user, uploading], isStreaming: true))

        let tapback = ToolCall(id: "r", name: "mcp__rxcode-ide__ide__agent_tapback")
        let reacting = ChatMessage(role: .assistant, blocks: [.toolCall(tapback)], isStreaming: true)
        #expect(!ChatTranscriptListItem.agentShowsTyping(messages: [user, reacting], isStreaming: true))
    }

    @Test("replies and tapbacks round trip through their message text")
    func markup() throws {
        let reply = AgentMessageMarkup.reply(to: "Want me to ship\n it?", text: "Yes, go")
        #expect(reply == "> ↩︎ Want me to ship it?\n\nYes, go")
        let parsed = AgentMessageMarkup.parseReply(reply)
        #expect(parsed.quote == "Want me to ship it?")
        #expect(parsed.text == "Yes, go")
        #expect(AgentMessageMarkup.parseReply("> just a quote\n\nhi").quote == nil)

        for tapback in AgentTapback.allCases {
            let text = AgentMessageMarkup.tapback(tapback, on: "Done!")
            let parsedTapback = try #require(AgentMessageMarkup.parseTapback(text))
            #expect(parsedTapback.tapback == tapback)
            #expect(parsedTapback.quote == "Done!")
        }
        #expect(AgentMessageMarkup.tapback(.love, on: "Done!") == "[Tapback] Loved “Done!”")
        let removed = try #require(AgentMessageMarkup.parseTapback(AgentMessageMarkup.tapback(nil, on: "Done!")))
        #expect(removed.tapback == nil)
        #expect(AgentMessageMarkup.parseTapback("Loved “Done!”") == nil)

        let long = String(repeating: "word ", count: 80)
        #expect(AgentMessageMarkup.key(AgentMessageMarkup.quote(long)) == AgentMessageMarkup.key(long))
    }

    @Test("tapbacks are hidden and land as reactions on the bubble they quote")
    func tapbackFolding() throws {
        let reply = ChatMessage(role: .assistant, content: "On it.\n\nWant me to ship it?")
        let messages = [
            ChatMessage(role: .user, content: "Check the build"),
            reply,
            ChatMessage(role: .user, content: AgentMessageMarkup.tapback(.love, on: "Want me to ship it?")),
            ChatMessage(role: .user, content: AgentMessageMarkup.tapback(.like, on: "Want me to ship it?")),
            ChatMessage(role: .user, content: AgentMessageMarkup.tapback(.laugh, on: "On it.")),
            ChatMessage(role: .user, content: AgentMessageMarkup.tapback(nil, on: "On it.")),
            ChatMessage(role: .user, content: AgentMessageMarkup.tapback(.like, on: "Nothing says this")),
        ]
        let items = ChatTranscriptListItem.items(for: messages, agentConversation: true)
        #expect(items.count == 2)
        let reactions = try #require(items.last?.agentLayout?.reactions)
        #expect(reactions == [AgentMessageMarkup.key("Want me to ship it?"): AgentBubbleReactions(user: .like)])
    }
    @Test("user and agent can react independently to the same user message")
    func ownMessageTapback() {
        let first = ChatMessage(role: .user, content: "Ready")
        let second = ChatMessage(role: .user, content: "Ready")
        let agent = ChatMessage(role: .assistant, content: AgentMessageMarkup.tapback(.love, on: "Ready"))
        func tap(_ value: AgentTapback?, on message: ChatMessage) -> ChatMessage {
            ChatMessage(role: .user, content: AgentMessageMarkup.tapback(value, on: "Ready", ownMessageID: message.id))
        }
        let history = [first, second, agent, tap(.like, on: first), tap(.laugh, on: second)]
        let both = ChatTranscriptListItem.items(for: history, agentConversation: true)
        #expect(both.count == 2)
        #expect(both[0].agentLayout?.reactions["Ready"] == AgentBubbleReactions(user: .like))
        #expect(both[1].agentLayout?.reactions["Ready"] == AgentBubbleReactions(user: .laugh, agent: .love))
        let removed = ChatTranscriptListItem.items(for: history + [tap(nil, on: second)], agentConversation: true)
        #expect(removed[1].agentLayout?.reactions["Ready"] == AgentBubbleReactions(agent: .love))
    }

    @Test("image reactions identify the message and photo independently of captions and filenames")
    func imageTapbacks() {
        var incoming = ChatMessage(role: .assistant, content: "Photos")
        incoming.attachmentPaths = ["/a/photo.jpg", "/b/photo.jpg"].map { .init(name: "photo.jpg", path: $0, type: "image") }
        var outgoing = ChatMessage(role: .user)
        outgoing.attachmentPaths = incoming.attachmentPaths
        let first = "Photo 1 in message \(incoming.id.uuidString)"
        let second = "Photo 2 in message \(incoming.id.uuidString)"
        let own = "Photo 1 in message \(outgoing.id.uuidString)"
        let history = [
            incoming, outgoing,
            ChatMessage(role: .user, content: AgentMessageMarkup.tapback(.love, on: first)),
            ChatMessage(role: .user, content: AgentMessageMarkup.tapback(.like, on: second)),
            ChatMessage(role: .user, content: AgentMessageMarkup.tapback(nil, on: first)),
            ChatMessage(role: .assistant, content: AgentMessageMarkup.tapback(.laugh, on: own))
        ]
        let items = ChatTranscriptListItem.items(for: history, agentConversation: true)
        #expect(items.count == 2)
        #expect(items.first?.agentLayout?.reactions == [second: AgentBubbleReactions(user: .like)])
        #expect(items.last?.agentLayout?.reactions == [own: AgentBubbleReactions(agent: .laugh)])
    }

    @Test("agent tapbacks target the latest matching user body and preserve the accompanying reply")
    func incomingTapback() throws {
        let previous = ChatMessage(role: .user, content: "Ship it")
        let quoted = ChatMessage(role: .user, content: AgentMessageMarkup.reply(to: "Ready?", text: "Ship it"))
        let reply = AgentMessageMarkup.reply(to: "Ship it", text: "On its way.")
        let reaction = ChatMessage(role: .assistant, content: AgentMessageMarkup.tapback(.like, on: "Ship it") + "\n\n" + reply)
        let items = ChatTranscriptListItem.items(for: [previous, quoted, reaction], agentConversation: true)
        #expect(items.count == 3)
        #expect(items[0].agentLayout?.reactions.isEmpty == true)
        #expect(items[1].agentLayout?.reactions == ["Ship it": AgentBubbleReactions(agent: .like)])
        #expect(items[1].agentLayout?.receivedTapback?.messageID == reaction.id)
        guard case .message(let visible) = items[2].kind else { Issue.record("Missing reply"); return }
        #expect(visible.content == reply)
        #expect(agentTextParagraphs(of: visible) == ["On its way."])

        let removal = ChatMessage(role: .assistant, content: AgentMessageMarkup.tapback(nil, on: "Ship it"))
        let removed = ChatTranscriptListItem.items(for: [quoted, removal], agentConversation: true)
        #expect(removed.count == 1)
        #expect(removed.first?.agentLayout?.reactions.isEmpty == true)
        #expect(removed.first?.agentLayout?.receivedTapback == nil)
    }

    @Test("a truncated agent tapback waits for the line to finish and uses the full bubble key")
    func truncatedIncomingTapback() throws {
        let target = ChatMessage(role: .user, content: "不需要打开")
        let latest = ChatMessage(role: .user, content: "我知道了")
        var reaction = ChatMessage(role: .assistant, content: "[Tapback] Liked “不需要", isStreaming: true)

        let partial = ChatTranscriptListItem.items(for: [target, latest, reaction], agentConversation: true)
        #expect(partial.count == 2)
        #expect(partial.first?.agentLayout?.reactions.isEmpty == true)

        reaction.isStreaming = false
        let finished = ChatTranscriptListItem.items(for: [target, latest, reaction], agentConversation: true)
        #expect(finished.count == 2)
        #expect(finished.first?.agentLayout?.reactions == [target.content: AgentBubbleReactions(agent: .like)])
        #expect(finished.first?.agentLayout?.receivedTapback?.messageID == reaction.id)
        #expect(finished.last?.agentLayout?.reactions.isEmpty == true)
    }

    @Test("a truncated agent tapback keeps the written reply when the target is ambiguous or missing")
    func unmatchedIncomingTapback() {
        let first = ChatMessage(role: .user, content: "Check the build")
        let second = ChatMessage(role: .user, content: "Check the tests")
        let reply = ChatMessage(role: .assistant, content: "[Tapback] Liked “Check the\n\nI’ll take a look.")

        for users in [[first, second], [ChatMessage(role: .user, content: "Thanks")]] {
            let messages = users + [reply]
            let items = ChatTranscriptListItem.items(for: messages, agentConversation: true)
            #expect(items.count == messages.count)
            #expect(items.allSatisfy { $0.agentLayout?.reactions.isEmpty == true })
            #expect(ChatTranscriptListItem.agentReplyTexts(in: messages, since: reply.timestamp) == ["I’ll take a look."])
        }
    }
}
