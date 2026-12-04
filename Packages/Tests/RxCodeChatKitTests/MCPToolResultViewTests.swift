import Testing
import SwiftUI
import ViewInspector
import RxCodeCore
@testable import RxCodeChatKit

@MainActor
@Suite("MCP tool result view")
struct MCPToolResultViewTests {

    @Test("Codex image generation remains visible as an image card")
    func generatedImageCard() throws {
        var tool = ToolCall(id: "image-1", name: "imageGeneration", input: [:])
        tool.result = "{\"savedPath\":\"/missing/generated.png\",\"status\":\"completed\"}"
        let labels = try ToolResultView(toolCall: tool).inspect().findAll(ViewType.Text.self)
            .compactMap { try? $0.string() }
        #expect(labels.contains("Generated image"))
        #expect(labels.contains("Image not available"))
    }

    @Test("Generated images survive live Claude results and MCP result envelopes")
    func mediaResultPaths() throws {
        let payload = #"{"savedPath":"/tmp/a generated image.png"}"#
        let parts: JSONValue = .array([["type": "text", "text": .string(payload)]])
        let frame: JSONValue = ["message": ["content": [
            ["type": "tool_result", "tool_use_id": "media-1", "content": parts]
        ]]]
        let message = try JSONDecoder().decode(UserMessage.self, from: JSONEncoder().encode(frame))
        #expect(message.toolUseId == "media-1")
        #expect(!message.isError)
        var tool = ToolCall(id: "media-1", name: "ide__generate_media", input: ["kind": "image"])
        let envelope: JSONValue = ["content": parts]
        for result in [message.content, String(decoding: try JSONEncoder().encode(envelope), as: UTF8.self)] {
            tool.result = result
            #expect(GeneratedImageToolView(toolCall: tool, isStreaming: false).path == "/tmp/a generated image.png")
        }
    }

    @Test("Image failures display the original tool error")
    func mediaErrorMessage() throws {
        let frame = #"{"message":{"content":[{"type":"tool_result","tool_use_id":"image-1","is_error":true,"content":"Connection closed"}]}}"#
        let message = try JSONDecoder().decode(UserMessage.self, from: Data(frame.utf8))
        #expect(message.isError)
        let tool = ToolCall(id: "image-1", name: "ide__generate_media", input: ["kind": "image"],
                            result: message.content, isError: message.isError)
        let labels = try ToolResultView(toolCall: tool).inspect().findAll(ViewType.Text.self)
            .compactMap { try? $0.string() }
        #expect(labels.contains("Connection closed"))
    }

    @Test("Namespaced IDE actions have the same readable title in the transcript and details")
    func namespacedIDEToolLabels() throws {
        let tool = ToolCall(id: "todos", name: "mcp__rxcode-ide__ide__set_todos")
        let views = [
            AnyView(ChatTransientToolSummaryView(tools: [tool])),
            AnyView(ToolActivityGroupView(tools: [tool])),
            AnyView(ToolResultView(toolCall: tool)),
            AnyView(ToolCallDetailSheet(toolCall: tool)),
            AnyView(ToolActivityDetailView(tool: tool, isStreaming: true)),
        ]
        for view in views {
            let labels = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
            #expect(labels.contains("Updating to-dos"))
            #expect(!labels.contains(tool.name))
            #expect(!labels.contains("ide__set_todos"))
        }
    }

    private struct Host: View {
        let window = WindowState()
        let toolCall: ToolCall

        var body: some View {
            ToolResultView(toolCall: toolCall, isMessageStreaming: false)
                .environment(window)
        }
    }

    @Test("Tapping an MCP row is handled and the detail sheet renders JSON params and result")
    func tappingMCPRowAndRenderingDetailSheet() throws {
        let toolCall = makeMCPToolCall()
        let view = Host(toolCall: toolCall)
        ViewHosting.host(view: view)
        defer { ViewHosting.expel() }

        try view.inspect().find(ViewType.Button.self).tap()

        let detail = ToolCallDetailSheet(toolCall: toolCall)
        let labels = try detail.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }

        #expect(labels.contains("Call Params"))
        #expect(labels.contains("Result"))
        #expect(labels.contains { $0.contains("\"query\"") })
        #expect(labels.contains { $0.contains("\"ok\"") })
    }

    @Test("MCP detail sheet renders inside a narrow host")
    func detailSheetRendersInsideNarrowHost() throws {
        let detail = ToolCallDetailSheet(toolCall: makeMCPToolCall())
            .frame(width: 320, height: 560)
        ViewHosting.host(view: detail)
        defer { ViewHosting.expel() }

        let labels = try detail.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }

        #expect(labels.contains("Using an MCP tool"))
        #expect(labels.contains("Completed"))
        #expect(labels.contains("Call Params"))
        #expect(labels.contains("Result"))
    }

#if os(iOS)
    @Test("MCP row opens from the compact mobile chat bubble")
    func compactMobileBubbleOpensMCPRow() throws {
        let toolCall = makeMCPToolCall()
        let message = ChatMessage(role: .assistant, blocks: [.toolCall(toolCall)], isStreaming: false)
        let view = ChatMessageBubble(message: message)
        ViewHosting.host(view: view)
        defer { ViewHosting.expel() }

        try view.inspect().find(ViewType.Button.self).tap()

        let detail = ToolCallDetailSheet(toolCall: toolCall)
        let labels = try detail.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        #expect(labels.contains("Call Params"))
        #expect(labels.contains("Result"))
    }
#endif

    private func makeMCPToolCall() -> ToolCall {
        ToolCall(
            id: "mcp-1",
            name: "mcpToolCall",
            input: [
                "query": .string("saved preferences"),
                "limit": .number(10)
            ],
            result: #"{"ok":true,"items":[]}"#,
            isError: false
        )
    }
}
