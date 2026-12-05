#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import RxCodeChatKit

@MainActor
struct MarkdownSelectionTests {
    @Test("Markdown blocks share one native selection range")
    func selectAcrossBlocks() throws {
        _ = NSApplication.shared
        let baseURL = URL(fileURLWithPath: "/tmp/project", isDirectory: true)
        let host = NSHostingView(rootView: ScrollView {
            MarkdownContentView(text: """
            # Heading

            First **bold** [paragraph](guide.md#example).

            - First item
            - Second item

            | Name | Value |
            | --- | --- |
            | Size | Large |

            ```swift
            let size = 2
            print(size)
            ```

            Last paragraph.
            """, baseURL: baseURL)
            .padding(16)
        })
        host.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 300),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        host.layoutSubtreeIfNeeded()

        let text = try #require(markdownView(in: host))
        let passage = "bold paragraph.\n-\tFirst item\n-\tSecond item\nName\nValue\nSize\nLarge\nswift\nlet size = 2\nprint(size)\nLast"
        let range = NSRange(try #require(text.string.range(of: passage)), in: text.string)
        text.setSelectedRange(range)
        #expect(text.accessibilitySelectedText() == passage)
        let linkRange = NSRange(try #require(text.string.range(of: "paragraph")), in: text.string)
        let link = text.textStorage?.attribute(.link, at: linkRange.location, effectiveRange: nil) as? URL
        #expect(link?.absoluteString == "file:///tmp/project/guide.md#example")
    }

    @Test("Plan diagrams display ordered native labels and retain review annotations")
    func diagramInPlan() throws {
        let markdown = """
        First, choose a file.

        ```mermaid
        flowchart TD
            B --> C["Save the result"]
            A["Choose a file"] --> B["Preview changes"]
        ```

        Check the saved file.
        """
        let range = (markdown as NSString).range(of: "Preview changes")
        let view = MarkdownTextView(usingTextLayoutManager: false)
        view.display(text: markdown, baseURL: nil, style: .rxCodeChat, markedRanges: [range])
        let storage = try #require(view.textStorage)
        #expect(storage.string == "First, choose a file.\nChoose a file\n↓\nPreview changes\n↓\nSave the result\nCheck the saved file.")
        let label = (storage.string as NSString).range(of: "Preview changes")
        #expect(storage.attribute(.markdownAnnotation, at: label.location, effectiveRange: nil) as? Int == 0)
        let paragraph = storage.attribute(.paragraphStyle, at: label.location, effectiveRange: nil) as? NSParagraphStyle
        #expect(paragraph?.textBlocks.first is NSTextTableBlock)
        #expect(view.measure(width: 240, expandsHorizontally: true).height > 0)
    }

    @Test("Plan image previews draw the whole image within the measured bounds")
    func planImagePreview() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).tiff")
        let source = NSImage(size: NSSize(width: 800, height: 400), flipped: false) { rect in
            NSColor.red.setFill()
            rect.fill()
            NSColor.blue.setFill()
            NSRect(x: rect.midX, y: 0, width: rect.width / 2, height: rect.height).fill()
            return true
        }
        try #require(source.tiffRepresentation).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let host = NSHostingView(rootView: ScrollView {
            MarkdownContentView(text: "Before\n\n![Scene reference](\(url.absoluteString))\n\nAfter")
                .imagePreviews(maxHeight: 200)
        })
        host.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 350),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        host.layoutSubtreeIfNeeded()

        let view = try #require(markdownView(in: host))
        let storage = try #require(view.textStorage)
        let imageRange = (storage.string as NSString).range(of: "\u{FFFC}")
        try #require(imageRange.location != NSNotFound)
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(10)
        var attachment: NSTextAttachment?
        repeat {
            attachment = storage.attribute(.attachment, at: imageRange.location, effectiveRange: nil) as? NSTextAttachment
            if let attachment, view.textView(view, urlForContentsOf: attachment, at: imageRange.location) == url { break }
            try await Task.sleep(for: .milliseconds(10))
        } while clock.now < deadline
        let loaded = try #require(attachment)
        try #require(view.textView(view, urlForContentsOf: loaded, at: imageRange.location) == url)
        host.layoutSubtreeIfNeeded()
        #expect(view.bounds.height > 200)

        let layout = try #require(view.layoutManager)
        let container = try #require(view.textContainer)
        for (width, imageSize) in [(600.0, CGSize(width: 400, height: 200)), (180.0, CGSize(width: 180, height: 90))] {
            let size = view.measure(width: width, expandsHorizontally: true)
            let glyphs = layout.glyphRange(forCharacterRange: imageRange, actualCharacterRange: nil)
            let frame = layout.boundingRect(forGlyphRange: glyphs, in: container)
            #expect(layout.attachmentSize(forGlyphAt: glyphs.location) == imageSize)

            let canvas = NSImage(size: size)
            canvas.lockFocusFlipped(true)
            NSColor.white.setFill()
            NSRect(origin: .zero, size: size).fill()
            layout.drawGlyphs(forGlyphRange: layout.glyphRange(for: container), at: .zero)
            canvas.unlockFocus()

            let data = try #require(canvas.tiffRepresentation)
            let bitmap = try #require(NSBitmapImageRep(data: data))
            let scale = CGFloat(bitmap.pixelsWide) / size.width
            let left = bitmap.colorAt(x: Int((frame.minX + frame.width / 4) * scale), y: Int(frame.midY * scale))
            let right = bitmap.colorAt(x: Int((frame.maxX - frame.width / 4) * scale), y: Int(frame.midY * scale))
            #expect((left?.usingColorSpace(.deviceRGB)?.redComponent ?? 0) > 0.9)
            #expect((right?.usingColorSpace(.deviceRGB)?.blueComponent ?? 0) > 0.9)
        }
    }

    @Test("Unsupported diagrams keep all their Mermaid source")
    func unsupportedDiagrams() {
        for body in ["sequenceDiagram\nA->>B: Save", "flowchart TD\nA --> B\nA --> C",
                     "flowchart TD\nA --> B --> A", "flowchart TD\nA --> B\nC --> D",
                     "flowchart TD\nA -->"] {
            let view = MarkdownTextView(usingTextLayoutManager: false)
            view.display(text: "```mermaid\n" + body + "\n```", baseURL: nil, style: .rxCodeChat)
            #expect(view.string.contains(body))
        }
    }

    private func markdownView(in view: NSView) -> MarkdownTextView? {
        (view as? MarkdownTextView) ?? view.subviews.lazy.compactMap { markdownView(in: $0) }.first
    }

    @Test("Review annotations use the exact source occurrence across Markdown runs")
    func annotatedMarkdown() throws {
        _ = NSApplication.shared
        let markdown = "## Draft\n\n- 👩‍💻 First **save** then `save` via [docs](https://example.org).\n\n```swift\nlet saved = true\n```"
        let source = markdown as NSString
        let first = source.range(of: "**save** then")
        let code = source.range(of: "saved = true")
        let deleted = NSRange(location: source.range(of: "via").location, length: 0)
        let view = MarkdownTextView(usingTextLayoutManager: false)
        view.display(text: markdown, baseURL: nil, style: .rxCodeChat, markedRanges: [first, code, deleted])
        _ = view.measure(width: 400, expandsHorizontally: true)
        let storage = try #require(view.textStorage)
        let text = storage.string as NSString
        try #require(text.contains("First save then save ⌫via docs."))
        let bold = text.range(of: "save then")
        #expect(storage.attribute(.markdownAnnotation, at: bold.location, effectiveRange: nil) as? Int == 0)
        let underline = storage.attribute(.underlineStyle, at: NSMaxRange(bold) - 1, effectiveRange: nil) as? Int
        #expect(underline == NSUnderlineStyle.single.union(.patternDot).rawValue)
        let unmarked = text.range(of: "save ⌫")
        #expect(storage.attribute(.markdownAnnotation, at: unmarked.location, effectiveRange: nil) == nil)
        let codeLocation = text.range(of: "saved = true").location
        #expect(storage.attribute(.markdownAnnotation, at: codeLocation, effectiveRange: nil) as? Int == 1)
        let docs = try #require(storage.attribute(.link, at: text.range(of: "docs").location, effectiveRange: nil) as? URL)
        #expect(docs.absoluteString == "https://example.org")

        var opened: Int?
        view.openAnnotation = { index, rect in if !rect.isEmpty { opened = index } }
        let marker = text.range(of: "⌫").location
        let link = try #require(storage.attribute(.link, at: marker, effectiveRange: nil))
        #expect(view.textView(view, clickedOnLink: link, at: marker))
        #expect(opened == 2)
    }

    @Test("The strike advances over the original passage and resets on a revision")
    func animatedStrike() throws {
        let view = MarkdownTextView(usingTextLayoutManager: false)
        let passage = "Write atomically."
        view.display(text: passage, baseURL: nil, style: .rxCodeChat,
                     markedRanges: [NSRange(location: 6, length: 10)], striking: true)
        let layout = try #require(view.layoutManager)
        view.setStrikeProgress(0.5)
        #expect(layout.temporaryAttribute(.strikethroughStyle, atCharacterIndex: 10, effectiveRange: nil) != nil)
        #expect(layout.temporaryAttribute(.strikethroughStyle, atCharacterIndex: 11, effectiveRange: nil) == nil)
        view.setStrikeProgress(1)
        #expect(layout.temporaryAttribute(.strikethroughStyle, atCharacterIndex: 15, effectiveRange: nil) != nil)
        view.display(text: "New", baseURL: nil, style: .rxCodeChat)
        #expect(layout.temporaryAttribute(.strikethroughStyle, atCharacterIndex: 1, effectiveRange: nil) == nil)
    }

    @Test("Settled selections report their text, bounds, and source Markdown range")
    func selectionMapsToSource() async throws {
        let markdown = "# Plan\n\n- First **bold** step\n- Second step\n\nLast line."
        let view = MarkdownTextView(usingTextLayoutManager: false)
        var reported: [MarkdownTextSelection?] = []
        view.onSelect = { reported.append($0) }
        view.display(text: markdown, baseURL: nil, style: .rxCodeChat, tracksSource: true)
        _ = view.measure(width: 400, expandsHorizontally: true)

        let rendered = view.string as NSString
        let bold = rendered.range(of: "bold step")
        view.setSelectedRange(bold)
        await Task.yield()
        let selection = try #require(reported.last ?? nil)
        #expect(selection.text == "bold step")
        #expect(!selection.bounds.isEmpty)
        let source = try #require(selection.sourceRange)
        #expect((markdown as NSString).substring(with: source) == "bold** step")

        let span = rendered.range(of: "Second step\nLast")
        let multiline = try #require(view.selection(for: span)?.sourceRange)
        #expect((markdown as NSString).substring(with: multiline) == "Second step\n\nLast")

        selection.clear()
        await Task.yield()
        #expect(view.selectedRange().length == 0)
        #expect(reported.last.map { $0 == nil } == true)
    }

}
#endif
