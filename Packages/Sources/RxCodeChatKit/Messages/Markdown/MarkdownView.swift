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
            if usesConversationLayout, let reply = Self.conversationText(from: text) {
                ChatTextContentView(attributed: reply, size: style.bodyFontSize, color: style.bodyColor,
                                    lineSpacing: style.lineSpacing)
            } else {
                content
            }
        }
        .tint(style.accentColor)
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
        if !markedRanges.isEmpty || selectionHandler != nil ||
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
                onSelect: selectionHandler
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
