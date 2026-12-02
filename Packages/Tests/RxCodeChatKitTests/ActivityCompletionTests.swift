import Foundation
import Testing
import SwiftUI
import ViewInspector
import RxCodeCore
@testable import RxCodeChatKit

/// Codex closes each computer-use activity with a `::browser-complete{title="…"}`
/// message. The transcript folds it into the tool group it closes instead of
/// showing the raw directive.
@MainActor
struct ActivityCompletionTests {
    private func browserCall(_ id: String, title: String, result: String? = "ok") -> ToolCall {
        ToolCall(id: id, name: "mcp__cua_repl__js", input: [
            "title": .string(title), "code": .string("await chrome.click(1)"),
        ], result: result)
    }

    private func assistant(_ blocks: [MessageBlock], streaming: Bool = false) -> ChatMessage {
        ChatMessage(role: .assistant, blocks: blocks, isStreaming: streaming)
    }

    private func completion(_ title: String) -> String {
        "::browser-complete{title=\"\(title)\"}"
    }

    /// Mirrors the reported turn: narration, four tool calls, the completion message
    /// (stored together with the next tool call), then the next activity.
    @Test func completionClosesThePrecedingToolGroup() {
        for streaming in [true, false] {
            let messages = [
                assistant([
                    .text("I'll upload the avatar in Chrome."),
                    .toolCall(ToolCall(id: "bash", name: "Bash", result: "ok")),
                ], streaming: streaming),
                assistant([.toolCall(ToolCall(id: "todos-1", name: "mcp__rxcode-ide__ide__set_todos", result: "ok"))],
                          streaming: streaming),
                assistant([.toolCall(browserCall("cua-1", title: "Opening the signed-in Chrome session"))],
                          streaming: streaming),
                assistant([.toolCall(browserCall("cua-2", title: "Finding the profile photo control"))],
                          streaming: streaming),
                assistant([
                    .text(completion("Located Workspace profile photo settings")),
                    .toolCall(ToolCall(id: "todos-2", name: "mcp__rxcode-ide__ide__set_todos", result: "ok")),
                ], streaming: streaming),
                assistant([.toolCall(browserCall("cua-3", title: "Opening the upload menu", result: nil))],
                          streaming: streaming),
            ]

            let groups = chatMessageGroups(messages)
            #expect(groups.count == 3)
            #expect(groups[0].isTransientGroup == false)
            #expect(groups[0].messages.flatMap(\.blocks).compactMap(\.text) == ["I'll upload the avatar in Chrome."])

            #expect(groups[1].isTransientGroup)
            #expect(groups[1].messages.flatMap(\.toolCalls).map(\.id) == ["bash", "todos-1", "cua-1", "cua-2"])
            #expect(chatActivityCompletion(in: groups[1].messages)?.title == "Located Workspace profile photo settings")

            #expect(groups[2].isTransientGroup)
            #expect(groups[2].messages.flatMap(\.toolCalls).map(\.id) == ["todos-2", "cua-3"])
            #expect(chatActivityCompletion(in: groups[2].messages) == nil)
            #expect(Set(groups.map(\.id)).count == groups.count)

            let rows = ChatTranscriptListItem.items(for: messages, transientGroupMinSize: streaming ? 1 : 2)
            #expect(rows.count == 3)
        }
    }

    @Test func aSingleToolCallWithACompletionIsStillGrouped() {
        let messages = [
            assistant([.toolCall(browserCall("cua-1", title: "Checking the window"))]),
            ChatMessage(role: .assistant, content: completion("Checked AI Grader window") + "\n"),
        ]
        let groups = chatMessageGroups(messages)
        #expect(groups.count == 1)
        #expect(groups.first?.isTransientGroup == true)
        #expect(chatActivityCompletion(in: groups.first?.messages ?? [])?.title == "Checked AI Grader window")
    }

    @Test func textGluedToACompletionBecomesItsOwnBubble() {
        let messages = [
            assistant([
                .toolCall(browserCall("cua-1", title: "Uploading the cover")),
                .toolCall(browserCall("cua-2", title: "Reloading the draft")),
            ]),
            assistant([
                .text(completion("Uploaded and verified Chippy cover") + "The cover is uploaded."),
                .toolCall(ToolCall(id: "bash", name: "Bash", result: "ok")),
            ]),
        ]
        let groups = chatMessageGroups(messages)
        #expect(groups.count == 3)
        #expect(groups[0].isTransientGroup)
        #expect(chatActivityCompletion(in: groups[0].messages)?.title == "Uploaded and verified Chippy cover")
        #expect(groups[1].isTransientGroup == false)
        #expect(groups[1].messages.flatMap(\.blocks).compactMap(\.text) == ["The cover is uploaded."])
        #expect(groups[2].messages.flatMap(\.toolCalls).map(\.id) == ["bash"])
    }

    @Test func completionWithoutToolsStandsAlone() {
        let messages = [
            ChatMessage(role: .assistant, content: "Stopping the browser work."),
            ChatMessage(role: .assistant, content: completion("Stopped browser work")),
        ]
        let groups = chatMessageGroups(messages)
        #expect(groups.count == 2)
        #expect(groups.allSatisfy { !$0.isTransientGroup })
    }

    @Test func textPiecesLeavePlainMarkdownUntouched() {
        let plain = "Use `std::vector` here.\n\n```cpp\n::browser-complete{title=\"Example\"}\n```\n"
        #expect(chatTextPieces(plain) == [.markdown(plain)])

        let pieces = chatTextPieces("Done.\n\n" + completion("Verified the avatar") + "\n\nNext step.")
        #expect(pieces.count == 3)
        #expect(pieces.first == .markdown("Done.\n\n"))
        if case .completion(let directive) = pieces[1] {
            #expect(directive.title == "Verified the avatar")
        } else {
            Issue.record("Expected the completion between the two paragraphs")
        }
        #expect(pieces.last == .markdown("\nNext step."))
    }

    @Test func groupViewsShowTheCompletionTitle() throws {
        let view = ToolActivityGroupView(
            tools: [browserCall("cua-1", title: "Checking the window")],
            completionTitle: "Checked AI Grader window"
        )
        let labels = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        #expect(labels.contains("Checked AI Grader window"))
        #expect(!labels.contains("Checking the window"))
    }

    #if os(macOS)
    private struct BubbleHost: View {
        let message: ChatMessage
        let bridge = ChatBridge()

        var body: some View {
            MessageBubble(message: message).environment(bridge)
        }
    }

    @Test func desktopGroupHeaderShowsTheCompletionTitle() throws {
        let messages = [
            assistant([.toolCall(browserCall("cua-1", title: "Opening the signed-in Chrome session"))]),
            assistant([.toolCall(browserCall("cua-2", title: "Finding the profile photo control"))]),
            ChatMessage(role: .assistant, content: completion("Located Workspace profile photo settings")),
        ]
        let labels = try ChatTransientGroupSummaryView(messages: messages).inspect()
            .findAll(ViewType.Text.self).compactMap { try? $0.string() }
        #expect(labels.contains("Located Workspace profile photo settings"))
        #expect(labels.contains("2 tool calls"))
        #expect(!labels.contains { $0.contains("::browser-complete") })
    }

    @Test func runningGroupNamesTheLatestComputerUseStep() throws {
        let view = ChatTransientToolSummaryView(tools: [
            browserCall("cua-1", title: "Opening the signed-in Chrome session"),
            browserCall("cua-2", title: "Opening the upload menu", result: nil),
        ], isStreaming: true)
        let labels = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        #expect(labels.contains("Opening the upload menu"))
        #expect(labels.contains("2 tool calls"))
    }

    @Test func bubbleRendersACompletionAsARowAndKeepsGluedText() throws {
        let message = ChatMessage(
            role: .assistant,
            content: completion("Uploaded and verified Chippy cover") + "The cover is uploaded."
        )
        let inspected = try BubbleHost(message: message).inspect()
        let labels = inspected.findAll(ViewType.Text.self).compactMap { try? $0.string() }
        #expect(labels.contains("Uploaded and verified Chippy cover"))
        let markdown = try inspected.findAll(MarkdownContentView.self).map { try $0.actualView().text }
        #expect(markdown == ["The cover is uploaded."])
    }

    @Test func bubbleHidesADirectiveThatIsStillStreaming() throws {
        let message = ChatMessage(
            role: .assistant,
            content: "Checking the page.\n::browser-complete{title=\"Verified the",
            isStreaming: true
        )
        let inspected = try BubbleHost(message: message).inspect()
        let markdown = try inspected.findAll(MarkdownContentView.self).map { try $0.actualView().text }
        #expect(markdown == ["Checking the page.\n"])
    }
    #endif
}
