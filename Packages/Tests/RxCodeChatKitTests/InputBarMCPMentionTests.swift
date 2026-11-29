#if os(macOS)
import AppKit
import SwiftUI
import Testing
import RxCodeCore
@testable import RxCodeChatKit

@MainActor
struct InputBarMCPMentionTests {
    @Test func restoredAndEditedMentionsDrawInlineChips() async throws {
        _ = NSApplication.shared
        let state = WindowState()
        let bridge = ChatBridge()
        bridge.workingDirectory = "/fixture"
        var lookups = 0
        bridge.mcpMentionNamesHandler = { _ in
            lookups += 1
            return ["Notion", "NotionTeam", "git tools"]
        }
        state.inputText = "@NotionTeam use this notion"
        let host = NSHostingView(rootView: InputBarView(
            windowState: state, chatBridge: bridge, accessory: EmptyView()
        ) { EmptyView() })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 240),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let chips = try #require(chipBackground(in: host))
        let editor = try #require(chips.editor)
        for _ in 0..<100 where chips.mentions.ranges(in: editor.string).isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        host.layoutSubtreeIfNeeded()
        #expect(editor.string == state.inputText)
        #expect(chips.mentions.ranges(in: editor.string) == [NSRange(location: 0, length: 11)])
        let rect = host.convert(chips.bounds, from: chips)
        func renderEditor() throws -> Data {
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: rect))
            host.cacheDisplay(in: rect, to: bitmap)
            return try #require(bitmap.representation(using: .png, properties: [:]))
        }
        let withChip = try renderEditor()
        chips.isHidden = true
        let withoutChip = try renderEditor()
        #expect(withChip != withoutChip)
        chips.isHidden = false

        func replaceDraft(with text: String) {
            editor.setSelectedRange(NSRange(location: 0, length: (editor.string as NSString).length))
            editor.insertText(text, replacementRange: editor.selectedRange())
        }
        let previousLookups = lookups
        replaceDraft(with: "@NotionTe")
        for _ in 0..<100 where lookups == previousLookups { try await Task.sleep(for: .milliseconds(10)) }
        editor.doCommand(by: #selector(NSResponder.insertTab(_:)))
        #expect(state.inputText == "@NotionTeam ")
        #expect(chips.mentions.ranges(in: state.inputText) == [NSRange(location: 0, length: 11)])
        replaceDraft(with: "🙂 @git tools, @Notion dev@Notion @Notion/file @unknown")
        let text = editor.string as NSString
        #expect(state.inputText == editor.string)
        #expect(chips.mentions.ranges(in: editor.string).map { text.substring(with: $0) } == ["@git tools", "@Notion"])
    }

    private func chipBackground(in view: NSView) -> MCPMentionChipBackground? {
        if let chips = view as? MCPMentionChipBackground { return chips }
        return view.subviews.lazy.compactMap { chipBackground(in: $0) }.first
    }
}
#endif
