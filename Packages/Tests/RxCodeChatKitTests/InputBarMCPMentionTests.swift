#if os(macOS)
import AppKit
import SwiftUI
import Testing
import RxCodeCore
@testable import RxCodeChatKit

@MainActor
struct InputBarMCPMentionTests {
    @Test func mentionPopupFitsBetweenComposerAndViewportEdges() {
        let above = AtMentionPopupPlacement(
            composerHeight: 100, viewport: CGRect(x: 0, y: -400, width: 640, height: 850)
        )
        #expect(above.height == 320)
        #expect(above.top == -324)

        let below = AtMentionPopupPlacement(
            composerHeight: 100, viewport: CGRect(x: 0, y: -120, width: 640, height: 450)
        )
        #expect(below.top == 104)
        #expect(below.height == 226)

        let shortenedAbove = AtMentionPopupPlacement(
            composerHeight: 100, viewport: CGRect(x: 0, y: -220, width: 640, height: 450)
        )
        #expect(shortenedAbove.height == 216)
        #expect(shortenedAbove.top == -220)
    }

    @Test func categoryArrowsFilterSuggestionsAndNewMentionStartsInAll() async throws {
        let app = NSApplication.shared
        let state = WindowState()
        let bridge = ChatBridge()
        let checkout = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: checkout) }
        try Data().write(to: checkout.appendingPathComponent("CategoryFixture.swift"))
        bridge.workingDirectory = checkout.path
        bridge.mcpMentionNamesHandler = { _ in ["CategoryFixture Worker"] }
        bridge.projectMentionCandidatesHandler = {
            [.init(id: "fixture-project", name: "CategoryFixture Workspace", scope: .macWorkspace)]
        }

        let host = NSHostingView(rootView: InputBarView(
            windowState: state, chatBridge: bridge, accessory: EmptyView()
        ) { EmptyView() })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 420),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        host.layoutSubtreeIfNeeded()
        let editor = try #require(chipBackground(in: host)?.editor)
        try #require(window.makeFirstResponder(editor))

        func edit(_ text: String, at cursor: Int? = nil) async throws {
            let previous = NSRange(location: 0, length: editor.string.utf16.count)
            editor.insertText(text, replacementRange: previous)
            if let cursor { editor.setSelectedRange(NSRange(location: cursor, length: 0)) }
            try await Task.sleep(for: .milliseconds(75))
            host.layoutSubtreeIfNeeded()
        }

        func arrow(right: Bool) throws {
            let functionKey = right ? NSRightArrowFunctionKey : NSLeftArrowFunctionKey
            let characters = String(UnicodeScalar(functionKey)!)
            let event = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [.numericPad, .function],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: characters, charactersIgnoringModifiers: characters,
                isARepeat: false, keyCode: right ? 124 : 123
            ))
            try #require(event.window === window)
            app.sendEvent(event)
        }

        try await edit("@CategoryFixture")
        try arrow(right: true) // All → MCP
        try arrow(right: true) // MCP → Files
        try await Task.sleep(for: .milliseconds(75))
        editor.doCommand(by: #selector(NSResponder.insertTab(_:)))
        #expect(state.inputText == "@CategoryFixture.swift ")

        try await edit("Check @CategoryFixture Wor tomorrow", at: "Check @CategoryFixture Wor".utf16.count)
        try arrow(right: false) // All → Shortcuts
        try arrow(right: false) // Shortcuts → Projects
        editor.doCommand(by: #selector(NSResponder.insertTab(_:)))
        #expect(state.inputText == "Check @CategoryFixture Workspace tomorrow")
        #expect(state.selectedProjectMentions.map(\.id) == ["fixture-project"])
        #expect(editor.selectedRange().location == "Check @CategoryFixture Workspace ".utf16.count)

        try await edit("@CategoryFixture")
        editor.doCommand(by: #selector(NSResponder.insertTab(_:)))
        #expect(state.inputText == "@CategoryFixture Worker ")
    }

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
