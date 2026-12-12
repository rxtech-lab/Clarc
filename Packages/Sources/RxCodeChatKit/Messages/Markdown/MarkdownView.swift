import SwiftUI
import RxCodeCore
import AgentMarkdownUI

extension MarkdownStyle {
    public static var rxCodeChat: MarkdownStyle {
        MarkdownStyle(
            bodyFontSize: ClaudeTheme.messageSize(15),
            bodyColor: ClaudeTheme.textPrimary,
            secondaryColor: ClaudeTheme.textSecondary,
            accentColor: ClaudeTheme.accentText,
            codeTextColor: ClaudeTheme.textPrimary,
            codeBackground: ClaudeTheme.codeBackground,
            codeHeaderBackground: ClaudeTheme.codeHeaderBackground,
            borderColor: ClaudeTheme.border,
            tableHeaderBackground: ClaudeTheme.surfaceSecondary,
            lineSpacing: 3,
            blockSpacing: 8,
            cornerRadius: ClaudeTheme.cornerRadiusSmall
        )
    }

    /// Smaller body text for markdown shown inside compact chrome such as
    /// banners and callouts.
    public static var rxCodeCompact: MarkdownStyle {
        MarkdownStyle(
            bodyFontSize: ClaudeTheme.size(12),
            bodyColor: ClaudeTheme.textPrimary,
            secondaryColor: ClaudeTheme.textSecondary,
            accentColor: ClaudeTheme.accentText,
            codeTextColor: ClaudeTheme.textPrimary,
            codeBackground: ClaudeTheme.codeBackground,
            codeHeaderBackground: ClaudeTheme.codeHeaderBackground,
            borderColor: ClaudeTheme.border,
            tableHeaderBackground: ClaudeTheme.surfaceSecondary,
            lineSpacing: 2,
            blockSpacing: 6,
            cornerRadius: ClaudeTheme.cornerRadiusSmall
        )
    }

    /// Markdown styling tuned for the accent-tinted user bubble: text and
    /// inline accents derive from `userBubbleText` so they stay legible on the
    /// dark bubble background instead of using the global primary/accent colors.
    public static var rxCodeChatUser: MarkdownStyle {
        let text = ClaudeTheme.userBubbleText
        return MarkdownStyle(
            bodyFontSize: ClaudeTheme.messageSize(14),
            bodyColor: text,
            secondaryColor: text.opacity(0.85),
            accentColor: text,
            codeTextColor: ClaudeTheme.textPrimary,
            codeBackground: ClaudeTheme.codeBackground,
            codeHeaderBackground: text.opacity(0.08),
            borderColor: text.opacity(0.22),
            tableHeaderBackground: text.opacity(0.1),
            lineSpacing: 3,
            blockSpacing: 8,
            cornerRadius: ClaudeTheme.cornerRadiusSmall
        )
    }
}

/// Renders formatted Markdown in chat, document previews, and other surfaces.
public struct MarkdownContentView: View {
    let text: String
    let showsTrailingCursor: Bool
    let isCursorVisible: Bool
    let baseURL: URL?
    let style: MarkdownStyle
    let fadeNewText: Bool
    let expandsHorizontally: Bool
    let onOpenLink: MarkdownView.LinkHandler?
    @Environment(\.cloudMentionNames) private var mentionNames
    private var usesConversationLayout = false

    func asConversationText(_ enabled: Bool) -> Self {
        var copy = self
        copy.usesConversationLayout = enabled
        return copy
    }
    #if os(macOS)
    private var markedRanges: [NSRange] = []
    private var strikeProgress: CGFloat?
    private var openAnnotation: ((Int, CGRect) -> Void)?
    private var selectionHandler: ((MarkdownTextSelection?) -> Void)?
    private var selectionMenuItems: [MarkdownSelectionMenuItem] = []
    private var imagePreviewHeight: CGFloat?

    /// Limits images in the selectable renderer and lets readers open the originals.
    public func imagePreviews(maxHeight: CGFloat) -> Self {
        var copy = self
        copy.imagePreviewHeight = max(1, maxHeight)
        return copy
    }

    /// Reports the settled text selection, or `nil` once it collapses.
    public func onTextSelection(_ handler: @escaping (MarkdownTextSelection?) -> Void) -> Self {
        var copy = self
        copy.selectionHandler = handler
        return copy
    }

    /// Adds items to the top of the context menu shown for selected text.
    public func selectionMenu(_ items: [MarkdownSelectionMenuItem]) -> Self {
        var copy = self
        copy.selectionMenuItems = items
        return copy
    }

    /// Ranges refer to the UTF-16 source Markdown. The callback receives the
    /// tapped range's index and the bounds of the glyph that opened it.
    public func annotating(_ ranges: [NSRange], onOpen: @escaping (Int, CGRect) -> Void) -> Self {
        var copy = self
        copy.markedRanges = ranges
        copy.openAnnotation = onOpen
        return copy
    }

    public func crossingOut(_ ranges: [NSRange], progress: CGFloat) -> Self {
        var copy = self
        copy.markedRanges = ranges
        copy.strikeProgress = progress
        return copy
    }
    #endif

    public init(
        text: String,
        showsTrailingCursor: Bool = false,
        isCursorVisible: Bool = true,
        baseURL: URL? = nil,
        style: MarkdownStyle = .rxCodeChat,
        fadeNewText: Bool = false,
        expandsHorizontally: Bool = true,
        onOpenLink: MarkdownView.LinkHandler? = nil
    ) {
        self.text = text
        self.showsTrailingCursor = showsTrailingCursor
        self.isCursorVisible = isCursorVisible
        self.baseURL = baseURL
        self.style = style
        self.fadeNewText = fadeNewText
        self.expandsHorizontally = expandsHorizontally
        self.onOpenLink = onOpenLink
    }

    public var body: some View {
        Group {
            if let inline = inlineMentionText {
                MentionChipText(value: inline, outgoing: !usesConversationLayout)
                    .font(.system(size: style.bodyFontSize))
                    .foregroundStyle(style.bodyColor)
                    .lineSpacing(style.lineSpacing)
                    .textSelection(.enabled)
            } else if usesConversationLayout, let reply = Self.conversationText(from: text) {
                ChatTextContentView(attributed: reply, size: style.bodyFontSize, color: style.bodyColor,
                                    lineSpacing: style.lineSpacing)
            } else {
                content
            }
        }
        .tint(style.accentColor)
    }

    /// Keep block Markdown on its normal rendering path, including fenced code and images.
    private var inlineMentionText: AttributedString? {
        guard !mentionNames.isEmpty, text.contains("@"), !text.contains("!["),
              !MCPServerMentions(names: mentionNames, chatMentions: true).ranges(in: text).isEmpty else { return nil }
        if text.contains("\n") {
            guard let parsed = try? AttributedString(markdown: text),
                  parsed.runs.allSatisfy({ $0.presentationIntent?.components.allSatisfy { $0.kind == .paragraph } == true })
            else { return nil }
        }
        return try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
    }

    /// Keep the words and links, without the typography or spacing of a document.
    /// A standalone Markdown image still uses the image renderer.
    static func conversationText(from text: String) -> AttributedString? {
        guard let parsed = try? AttributedString(markdown: text) else { return AttributedString(text) }
        if parsed.runs.count == 1, parsed.runs.first?.imageURL != nil { return nil }

        var result = AttributedString()
        var previousTableRow: Int?
        for (intent, range) in parsed.runs[\.presentationIntent] {
            let components = intent?.components ?? []
            if components.first?.kind == .thematicBreak { continue }
            let tableRow = components.first { component in
                if case .tableRow = component.kind { return true }
                return component.kind == .tableHeaderRow
            }?.identity
            if !result.characters.isEmpty, result.characters.last != "\n" {
                result += AttributedString(tableRow != nil && tableRow == previousTableRow ? " · " : "\n")
            }
            let block = parsed[range]
            for run in block.runs {
                var segment = AttributedString(String(block[run.range].characters))
                segment.link = run.link ?? run.imageURL
                result += segment
            }
            previousTableRow = tableRow
        }
        return result
    }

    @ViewBuilder
    private var content: some View {
        #if os(macOS)
        if !markedRanges.isEmpty || selectionHandler != nil || !selectionMenuItems.isEmpty ||
            (!showsTrailingCursor && !fadeNewText && (imagePreviewHeight != nil || text.contains(where: \.isNewline))) {
            SelectableMarkdownView(
                text: text,
                baseURL: baseURL,
                style: style,
                expandsHorizontally: expandsHorizontally,
                imagePreviewHeight: imagePreviewHeight,
                onOpenLink: onOpenLink,
                markedRanges: markedRanges,
                strikeProgress: strikeProgress,
                openAnnotation: openAnnotation,
                onSelect: selectionHandler,
                selectionMenuItems: selectionMenuItems
            )
        } else {
            swiftUIMarkdown
        }
        #else
        swiftUIMarkdown
        #endif
    }

    private var swiftUIMarkdown: some View {
        MarkdownView(
            text: text,
            showsTrailingCursor: showsTrailingCursor,
            isCursorVisible: isCursorVisible,
            baseURL: baseURL,
            style: style,
            fadeNewText: fadeNewText,
            expandsHorizontally: expandsHorizontally,
            onOpenLink: onOpenLink
        )
    }
}

#Preview("Chat Markdown") {
    ScrollView {
        MarkdownContentView(text: """
        # H1 Heading
        ## H2 Subheading

        This is a **markdown** test with `inline code` and [a link](https://example.com).

        > This is a blockquote.

        - List item 1
        - **Bold** list item 2

        | Item | Value |
        | --- | --- |
        | Swift files | Many |

        ```swift
        func hello() {
            print("Hello")
        }
        ```
        """)
        .padding()
    }
    .frame(width: 500, height: 600)
    .background(ClaudeTheme.background)
}

public extension EnvironmentValues {
    @Entry var cloudMentionNames: [String] = []
}

/// Leave the original text intact for selection, copy, replies, and accessibility.
struct MentionChipText: View {
    @Environment(\.cloudMentionNames) private var names
    let value: AttributedString
    var outgoing = false

    var body: some View {
        rendered.textRenderer(ChipRenderer(outgoing: outgoing))
    }

    private var rendered: Text {
        let string = String(value.characters)
        let matches = MCPServerMentions(names: names, chatMentions: true).ranges(in: string)
        var result = Text(verbatim: "")
        var start = value.startIndex
        for match in matches {
            guard let range = Range(match, in: value),
                  value[range].runs.allSatisfy({ $0.link == nil && $0.inlinePresentationIntent?.contains(.code) != true })
            else { continue }
            let prefix = Text(AttributedString(value[start..<range.lowerBound]))
            let chip = Text(AttributedString(value[range])).fontWeight(.semibold).customAttribute(Chip())
            result = Text("\(result)\(prefix)\(chip)")
            start = range.upperBound
        }
        let end = Text(AttributedString(value[start...]))
        return Text("\(result)\(end)")
    }

    private struct Chip: TextAttribute {}

    private struct ChipRenderer: TextRenderer {
        let outgoing: Bool
        func draw(layout: Text.Layout, in context: inout GraphicsContext) {
            for line in layout {
                for run in line {
                    if run[Chip.self] != nil {
                        let rect = run.typographicBounds.rect.insetBy(dx: -2, dy: 0)
                        let color = outgoing ? Color.white.opacity(0.24) : Color.accentColor.opacity(0.16)
                        context.fill(Path(roundedRect: rect, cornerRadius: 5), with: .color(color))
                    }
                    context.draw(run)
                }
            }
        }
    }
}
