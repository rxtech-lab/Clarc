#if os(macOS)
import AgentMarkdownUI
import AppKit
import RxCodeCore
import SwiftUI

/// AppKit uses one text storage for the entire document, so a selection can
/// extend across headings, paragraphs, list items, and other Markdown blocks.
struct SelectableMarkdownView: NSViewRepresentable {
    @Environment(\.openURL) private var openURL

    let text: String
    let baseURL: URL?
    let style: MarkdownStyle
    let expandsHorizontally: Bool
    let imagePreviewHeight: CGFloat?
    let onOpenLink: MarkdownView.LinkHandler?
    let markedRanges: [NSRange]
    let strikeProgress: CGFloat?
    let openAnnotation: ((Int, CGRect) -> Void)?
    var onSelect: ((MarkdownTextSelection?) -> Void)?
    var selectionMenuItems: [MarkdownSelectionMenuItem] = []

    func makeNSView(context: Context) -> MarkdownTextView {
        MarkdownTextView(usingTextLayoutManager: false)
    }

    func updateNSView(_ view: MarkdownTextView, context: Context) {
        view.openLink = { url in
            if let onOpenLink {
                OpenURLAction(handler: onOpenLink)(url)
            } else {
                openURL(url)
            }
        }
        view.openAnnotation = openAnnotation
        view.onSelect = onSelect
        view.selectionMenuItems = selectionMenuItems
        view.display(text: text, baseURL: baseURL, style: style, imagePreviewHeight: imagePreviewHeight,
                     markedRanges: markedRanges, striking: strikeProgress != nil,
                     tracksSource: onSelect != nil)
        if let strikeProgress { view.setStrikeProgress(strikeProgress) }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: MarkdownTextView, context: Context) -> CGSize? {
        nsView.measure(width: proposal.width, expandsHorizontally: expandsHorizontally)
    }

    static func dismantleNSView(_ view: MarkdownTextView, coordinator: ()) {
        view.cancelImageLoads()
    }
}

/// A context menu item offered for selected text in a selectable Markdown view.
public struct MarkdownSelectionMenuItem {
    public let title: String
    public let systemImage: String?
    public let identifier: String
    /// Receives the selected text as displayed.
    public let action: @MainActor (String) -> Void

    public init(title: String, systemImage: String? = nil, identifier: String,
                action: @escaping @MainActor (String) -> Void) {
        self.title = title
        self.systemImage = systemImage
        self.identifier = identifier
        self.action = action
    }
}

/// A settled text selection in a selectable Markdown view.
public struct MarkdownTextSelection {
    /// The selected text as displayed.
    public let text: String
    /// The UTF-16 range of the selection in the source Markdown, when known.
    public let sourceRange: NSRange?
    /// The selection's bounds in the Markdown view's coordinate space.
    public let bounds: CGRect
    /// Collapses the selection in the text view.
    public let clear: @MainActor () -> Void
}

final class MarkdownTextView: NSTextView, NSTextViewDelegate {
    private struct Input: Equatable {
        var text: String
        var baseURL: URL?
        var colors: [Color]
        var metrics: [CGFloat]
        var imagePreviewHeight: CGFloat?
        var markedRanges: [NSRange]
        var striking: Bool
        var tracksSource: Bool
    }

    private var input: Input?
    private var codeButtons: [(header: Int, code: String, button: NSButton)] = []
    private var imageTasks: [Task<Void, Never>] = []
    var openLink: ((URL) -> Void)?
    var openAnnotation: ((Int, CGRect) -> Void)?
    /// Receives the settled selection: after the mouse is released, after
    /// keyboard selection changes, and `nil` when the selection collapses.
    var onSelect: ((MarkdownTextSelection?) -> Void)?
    var selectionMenuItems: [MarkdownSelectionMenuItem] = []
    private var sourceMap: MarkdownSourceMap?
    private var isTrackingMouse = false
    private var isApplyingInput = false
    private var reportedSelection: NSRange?
    private var strikeRanges: [NSRange] = []
    private var strikeProgress: CGFloat = 0

    func cancelImageLoads() {
        for task in imageTasks { task.cancel() }
        imageTasks.removeAll()
    }

    func display(text: String, baseURL: URL?, style: MarkdownStyle, imagePreviewHeight: CGFloat? = nil,
                 markedRanges: [NSRange] = [], striking: Bool = false, tracksSource: Bool = false) {
        let next = Input(text: text, baseURL: baseURL,
                         colors: [style.bodyColor, style.secondaryColor, style.accentColor, style.codeTextColor,
                                  style.codeBackground, style.codeHeaderBackground, style.borderColor, style.tableHeaderBackground],
                         metrics: [style.bodyFontSize, style.lineSpacing, style.blockSpacing],
                         imagePreviewHeight: imagePreviewHeight,
                         markedRanges: markedRanges, striking: striking, tracksSource: tracksSource)
        guard input != next else { return }
        let previousSelection = input?.text == text ? selectedRange() : nil
        input = next

        isEditable = false
        isSelectable = true
        isRichText = true
        isVerticallyResizable = false
        isHorizontallyResizable = false
        drawsBackground = false
        delegate = self
        textContainerInset = .zero
        textContainer?.lineFragmentPadding = 0
        textContainer?.widthTracksTextView = false
        textContainer?.heightTracksTextView = false
        // Links and change annotations style themselves; AppKit's default link
        // attributes would recolor every annotated passage in the accent color.
        linkTextAttributes = [.cursor: NSCursor.pointingHand]

        let document = MarkdownTextDocument(text: text, baseURL: baseURL, style: style, markedRanges: markedRanges,
                                            striking: striking, tracksSource: tracksSource,
                                            compactImagePlaceholder: imagePreviewHeight != nil)
        setStrikeProgress(0)
        strikeRanges = document.strikeRanges
        sourceMap = document.sourceMap
        isApplyingInput = true
        textStorage?.setAttributedString(document.content)
        if let previousSelection, NSMaxRange(previousSelection) <= document.content.length {
            setSelectedRange(previousSelection)
        }
        isApplyingInput = false
        reportSelection()

        for item in codeButtons { item.button.removeFromSuperview() }
        codeButtons = document.codeBlocks.enumerated().map { index, block in
            let button = NSButton(title: String(localized: "Copy", bundle: .module), target: self, action: #selector(copyCode(_:)))
            button.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
            button.font = .systemFont(ofSize: style.bodyFontSize * 0.73)
            button.imagePosition = .imageLeading
            button.isBordered = false
            button.tag = index
            button.sizeToFit()
            addSubview(button)
            return (block.header, block.code, button)
        }

        cancelImageLoads()
        imageTasks = document.images.map { image in
            Task { [weak self] in
                guard let data = try? await Self.loadImage(at: image.url), !Task.isCancelled,
                      let nativeImage = NSImage(data: data), nativeImage.isValid, let self else { return }
                let attachment = NSTextAttachment()
                attachment.attachmentCell = MarkdownImageCell(image: nativeImage, previewHeight: imagePreviewHeight,
                                                               sourceURL: imagePreviewHeight == nil ? nil : image.url)
                textStorage?.addAttribute(.attachment, value: attachment, range: image.range)
                invalidateIntrinsicContentSize()
                needsLayout = true
                needsDisplay = true
            }
        }
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    @concurrent private static func loadImage(at url: URL) async throws -> Data {
        if url.isFileURL {
            return try Data(contentsOf: url)
        }
        var request = URLRequest(url: url)
        request.cachePolicy = .returnCacheDataElseLoad
        return try await URLSession.shared.data(for: request).0
    }

    func measure(width proposedWidth: CGFloat?, expandsHorizontally: Bool) -> CGSize {
        guard let textContainer, let layoutManager else { return .zero }
        if let proposedWidth, proposedWidth <= 0 { return .zero }
        let width = proposedWidth.flatMap { $0.isFinite ? $0 : nil } ?? 640
        textContainer.containerSize = NSSize(width: max(1, width), height: .greatestFiniteMagnitude)
        layoutManager.ensureLayout(for: textContainer)
        let used = layoutManager.usedRect(for: textContainer)
        let measuredWidth = expandsHorizontally && proposedWidth?.isFinite == true ? width : min(width, ceil(used.maxX))
        return CGSize(width: measuredWidth, height: ceil(used.maxY))
    }

    override func layout() {
        super.layout()
        guard let textContainer, let layoutManager else { return }
        textContainer.containerSize = NSSize(width: max(1, bounds.width), height: .greatestFiniteMagnitude)
        for item in codeButtons {
            let glyph = layoutManager.glyphIndexForCharacter(at: item.header)
            let headerRect = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            var frame = item.button.frame
            frame.origin = NSPoint(x: max(headerRect.minX, headerRect.maxX - frame.width), y: headerRect.midY - frame.height / 2)
            item.button.frame = frame
        }
    }

    override func mouseDown(with event: NSEvent) {
        // NSTextView tracks the drag inside mouseDown, so the selection has
        // settled when it returns.
        isTrackingMouse = true
        super.mouseDown(with: event)
        isTrackingMouse = false
        reportSelection()
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event)
        let range = selectedRange()
        guard !selectionMenuItems.isEmpty, range.length > 0, let selected = selection(for: range)?.text else { return menu }
        let result = menu ?? NSMenu()
        for (index, item) in selectionMenuItems.enumerated() {
            let menuItem = NSMenuItem(title: item.title, action: #selector(performSelectionMenuItem(_:)), keyEquivalent: "")
            menuItem.target = self
            menuItem.representedObject = SelectionMenuPayload(index: index, text: selected)
            menuItem.identifier = NSUserInterfaceItemIdentifier(item.identifier)
            menuItem.setAccessibilityIdentifier(item.identifier)
            if let symbol = item.systemImage {
                menuItem.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            }
            result.insertItem(menuItem, at: index)
        }
        result.insertItem(.separator(), at: selectionMenuItems.count)
        return result
    }

    @objc private func performSelectionMenuItem(_ sender: NSMenuItem) {
        guard let payload = sender.representedObject as? SelectionMenuPayload,
              selectionMenuItems.indices.contains(payload.index) else { return }
        selectionMenuItems[payload.index].action(payload.text)
        let range = selectedRange()
        setSelectedRange(NSRange(location: NSMaxRange(range), length: 0))
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        guard !isTrackingMouse, !isApplyingInput else { return }
        reportSelection()
    }

    private func reportSelection() {
        guard let onSelect else { return }
        let range = selectedRange()
        let current = range.length > 0 ? range : nil
        guard current != reportedSelection else { return }
        reportedSelection = current
        // Selection can change while SwiftUI updates this view; report afterwards.
        Task { @MainActor [weak self] in
            guard let self, self.reportedSelection == current else { return }
            onSelect(current.flatMap { self.selection(for: $0) })
        }
    }

    func selection(for range: NSRange) -> MarkdownTextSelection? {
        guard let layoutManager, let textContainer, let storage = textStorage, NSMaxRange(range) <= storage.length else { return nil }
        let text = storage.attributedSubstring(from: range).string
            .replacingOccurrences(of: "⌫", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let glyphs = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        let bounds = layoutManager.boundingRect(forGlyphRange: glyphs, in: textContainer)
            .offsetBy(dx: textContainerOrigin.x, dy: textContainerOrigin.y)
        return MarkdownTextSelection(text: text, sourceRange: sourceMap?.sourceRange(forRendered: range), bounds: bounds) { [weak self] in
            guard let self, self.selectedRange() == range else { return }
            self.setSelectedRange(NSRange(location: NSMaxRange(range), length: 0))
        }
    }

    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        if let openAnnotation, let storage = textStorage, (0..<storage.length).contains(charIndex),
           let index = storage.attribute(.markdownAnnotation, at: charIndex, effectiveRange: nil) as? Int,
           let layoutManager, let textContainer {
            let glyph = layoutManager.glyphIndexForCharacter(at: charIndex)
            let rect = layoutManager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: textContainer)
            openAnnotation(index, rect.offsetBy(dx: textContainerOrigin.x, dy: textContainerOrigin.y))
            return true
        }
        guard let url = link as? URL, let openLink else { return false }
        openLink(url)
        return true
    }

    func textView(_ textView: NSTextView, urlForContentsOf textAttachment: NSTextAttachment, at charIndex: Int) -> URL? {
        (textAttachment.attachmentCell as? MarkdownImageCell)?.sourceURL
    }

    func setStrikeProgress(_ progress: CGFloat) {
        guard progress != strikeProgress, let layoutManager else { return }
        for range in strikeRanges {
            let before = Int(ceil(CGFloat(range.length) * strikeProgress))
            let after = Int(ceil(CGFloat(range.length) * progress))
            let changed = NSRange(location: range.location + min(before, after), length: abs(before - after))
            guard changed.length > 0 else { continue }
            if after > before {
                layoutManager.addTemporaryAttributes([
                    .strikethroughStyle: NSUnderlineStyle.single.rawValue,
                    .foregroundColor: NSColor.secondaryLabelColor
                ], forCharacterRange: changed)
            } else {
                layoutManager.removeTemporaryAttribute(.strikethroughStyle, forCharacterRange: changed)
                layoutManager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: changed)
            }
        }
        strikeProgress = progress
    }

    @objc private func copyCode(_ sender: NSButton) {
        guard codeButtons.indices.contains(sender.tag) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(codeButtons[sender.tag].code, forType: .string)
        sender.title = String(localized: "Copied", bundle: .module)
        sender.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)
        sender.sizeToFit()
        needsLayout = true
        Task { [weak self, weak sender] in
            try? await Task.sleep(for: .seconds(2))
            guard let sender else { return }
            sender.title = String(localized: "Copy", bundle: .module)
            sender.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
            sender.sizeToFit()
            self?.needsLayout = true
        }
    }
}

private final class SelectionMenuPayload: NSObject {
    let index: Int
    let text: String

    init(index: Int, text: String) {
        self.index = index
        self.text = text
    }
}

final class MarkdownTextDocument {
    struct ImageRequest {
        var url: URL
        var range: NSRange
    }

    let content = NSMutableAttributedString()
    private(set) var codeBlocks: [(header: Int, code: String)] = []
    private(set) var images: [ImageRequest] = []
    private(set) var strikeRanges: [NSRange] = []
    private(set) var sourceMap: MarkdownSourceMap?
    private let style: MarkdownStyle
    private let baseURL: URL?
    private let highlightCode: Bool
    private let compactImagePlaceholder: Bool
    private var tables: [Int: NSTextTable] = [:]
    private var quoteBlocks: [Int: NSTextTableBlock] = [:]

    init(text: String, baseURL: URL?, style: MarkdownStyle, markedRanges: [NSRange], striking: Bool,
         tracksSource: Bool = false, highlightCode: Bool = true, compactImagePlaceholder: Bool = false) {
        self.highlightCode = highlightCode
        self.compactImagePlaceholder = compactImagePlaceholder
        self.style = style
        self.baseURL = baseURL
        if !markedRanges.isEmpty || tracksSource { sourceMap = MarkdownSourceMap(markdown: text) }
        let parsed = (try? AttributedString(markdown: text, options: .init(
            failurePolicy: .returnPartiallyParsedIfPossible, appliesSourcePositionAttributes: sourceMap != nil)))
            ?? AttributedString(text)
        var previous: [PresentationIntent.IntentType] = []
        for (intent, range) in parsed.runs[\.presentationIntent] {
            let components = intent?.components ?? []
            appendBlock(parsed[range], components: components, previous: previous)
            previous = components
        }
        if content.length > 0 {
            content.deleteCharacters(in: NSRange(location: content.length - 1, length: 1))
        }
        if let sourceMap { mark(markedRanges, in: sourceMap, striking: striking) }
    }

    private func mark(_ ranges: [NSRange], in map: MarkdownSourceMap, striking: Bool) {
        var markers: [(offset: Int, index: Int)] = []
        for (index, source) in ranges.enumerated() {
            let visible = map.renderedRanges(for: source)
            if striking {
                strikeRanges.append(contentsOf: visible)
            } else if visible.isEmpty {
                markers.append((min(content.length, map.insertionPoint(for: source.location)), index))
            } else {
                for range in visible { content.addAttributes(annotationAttributes(index), range: range) }
            }
        }
        // Insert from the end so the source map still addresses the original layout.
        for (offset, index) in markers.sorted(by: { ($0.offset, $0.index) > ($1.offset, $1.index) }) {
            var attributes = annotationAttributes(index)
            attributes[.font] = NSFont.systemFont(ofSize: style.bodyFontSize)
            attributes[.foregroundColor] = NSColor(style.accentColor)
            attributes[.underlineStyle] = nil
            attributes[.toolTip] = String(localized: "Show change details", bundle: .module)
            if content.length > 0 {
                attributes[.paragraphStyle] = content.attribute(.paragraphStyle, at: min(offset, content.length - 1), effectiveRange: nil)
            }
            let marker = NSAttributedString(string: "⌫", attributes: attributes)
            content.insert(marker, at: offset)
            sourceMap?.shiftRendered(from: offset, by: marker.length)
            for i in codeBlocks.indices where codeBlocks[i].header >= offset { codeBlocks[i].header += marker.length }
            for i in images.indices where images[i].range.location >= offset { images[i].range.location += marker.length }
        }
    }

    /// Changed passages keep their regular text color and get a quiet dotted
    /// underline, so a heavily revised document still reads like a document.
    private func annotationAttributes(_ index: Int) -> [NSAttributedString.Key: Any] {
        [.markdownAnnotation: index, .link: URL(string: "rxcode-annotation:\(index)")!,
         .underlineStyle: NSUnderlineStyle.single.union(.patternDot).rawValue,
         .underlineColor: NSColor(style.accentColor).withAlphaComponent(0.6)]
    }

    private func appendBlock(
        _ block: AttributedSubstring,
        components: [PresentationIntent.IntentType],
        previous: [PresentationIntent.IntentType]
    ) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = style.lineSpacing
        paragraph.paragraphSpacingBefore = content.length == 0 ? 0 : style.blockSpacing
        var size = style.bodyFontSize
        var weight: NSFont.Weight = .regular
        var color = style.bodyColor
        switch components.first?.kind {
        case .header(let level):
            size = style.headingFontSize(level: level)
            weight = level <= 2 ? .bold : .semibold
        case .codeBlock(let language):
            appendCode(String(block.characters), language: language, paragraph: paragraph, position: block.runs.first?.markdownSourcePosition)
            return
        case .tableCell(let column):
            let cell = tableCell(column: column, components: components)
            paragraph.textBlocks = cell.map { [$0] } ?? []
            paragraph.paragraphSpacingBefore = 0
            size *= 0.92
            if components.contains(where: { $0.kind == .tableHeaderRow }) {
                weight = .semibold
            } else {
                color = style.secondaryColor
            }
        case .thematicBreak:
            let rule = blockCell(table: NSTextTable(), row: 0, column: 0, background: style.borderColor, padding: 0)
            paragraph.textBlocks = [rule]
            append(" \n", font: .systemFont(ofSize: 1), color: color, paragraph: paragraph)
            return
        default:
            break
        }

        let quote = components.first(where: { $0.kind == .blockQuote })
        if let quote {
            color = style.secondaryColor
            if paragraph.textBlocks.isEmpty {
                paragraph.textBlocks = [quoteBlock(identity: quote.identity)]
                paragraph.paragraphSpacingBefore = 0
            }
        }

        if let itemIndex = components.firstIndex(where: {
            if case .listItem = $0.kind { return true }
            return false
        }), case .listItem(let number) = components[itemIndex].kind {
            let list = components.dropFirst(itemIndex + 1).first
            let ordered = list?.kind == .orderedList
            let marker = ordered ? "\(number)." : "-"
            let nesting = components.filter { $0.kind == .orderedList || $0.kind == .unorderedList }.count - 1
            paragraph.firstLineHeadIndent += CGFloat(max(0, nesting)) * 18
            let markerFont = NSFont.monospacedDigitSystemFont(ofSize: size, weight: .semibold)
            let markerWidth = (marker as NSString).size(withAttributes: [.font: markerFont]).width
            paragraph.headIndent = paragraph.firstLineHeadIndent + max(12, ceil(markerWidth)) + 8
            paragraph.tabStops = [NSTextTab(textAlignment: .left, location: paragraph.headIndent)]
            if let list, previous.contains(where: { $0.identity == list.identity }) {
                paragraph.paragraphSpacingBefore = 5
            }
            if !previous.contains(where: { $0.identity == components[itemIndex].identity }) {
                append(marker + "\t", font: markerFont, color: style.accentColor, paragraph: paragraph)
            } else {
                paragraph.firstLineHeadIndent = paragraph.headIndent
            }
        }

        for run in block.runs {
            let start = content.length
            defer { sourceMap?.record(run.markdownSourcePosition, in: content, from: start) }
            let value = String(block[run.range].characters)
            let intent = run.inlinePresentationIntent ?? []
            if let imageURL = run.imageURL, block.runs.count == 1 {
                appendImage(url: imageURL, alt: value, paragraph: paragraph)
                continue
            }
            if intent.contains(.inlineHTML) || intent.contains(.blockHTML),
               let image = Self.htmlImage(value) {
                appendImage(url: image.url, alt: image.alt, paragraph: paragraph)
                continue
            }
            let isCode = intent.contains(.code)
            let runWeight: NSFont.Weight = intent.contains(.stronglyEmphasized) ? .semibold : weight
            var font = isCode ? NSFont.monospacedSystemFont(ofSize: size, weight: .regular) : .systemFont(ofSize: size, weight: runWeight)
            if intent.contains(.emphasized) {
                font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
            }
            let link = run.link.map(resolve)
            var attributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: NSColor(link != nil ? style.accentColor : isCode ? style.codeTextColor : color),
                .paragraphStyle: paragraph
            ]
            attributes[.link] = link
            if link != nil { attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue }
            if isCode { attributes[.backgroundColor] = NSColor(style.codeBackground) }
            if intent.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            let visible = quote != nil && intent.contains(.softBreak) ? "\n" : value
            content.append(NSAttributedString(string: visible, attributes: attributes))
        }
        append("\n", font: .systemFont(ofSize: size, weight: weight), color: color, paragraph: paragraph)
    }

    private func appendCode(_ source: String, language: String?, paragraph: NSMutableParagraphStyle, position: AttributedString.MarkdownSourcePosition?) {
        if language?.lowercased() == "mermaid", let diagram = MermaidFlowchart(source) {
            appendFlowchart(diagram, paragraph: paragraph, position: position)
            return
        }
        let code = source.hasSuffix("\n") ? String(source.dropLast()) : source
        let table = NSTextTable()
        table.numberOfColumns = 1
        let header = paragraph.mutableCopy() as! NSMutableParagraphStyle
        header.textBlocks = [blockCell(table: table, row: 0, column: 0, background: style.codeHeaderBackground, padding: 6)]
        codeBlocks.append((content.length, code))
        let label = (language?.isEmpty == false ? language : nil) ?? " "
        append(label + "\n", font: .monospacedSystemFont(ofSize: style.bodyFontSize * 0.73, weight: .medium),
               color: style.secondaryColor, paragraph: header)
        paragraph.paragraphSpacingBefore = 0
        paragraph.textBlocks = [blockCell(table: table, row: 1, column: 0, background: style.codeBackground, padding: 12)]
        let size = style.bodyFontSize * 0.88
        let start = content.length
        if highlightCode, let language, !language.isEmpty, !code.isEmpty {
            let highlighted = NSMutableAttributedString(attributedString: SyntaxHighlighter.highlightNS(
                code, language: language, fontSize: size, colors: ThemeStore.shared.colors
            ))
            highlighted.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: highlighted.length))
            content.append(highlighted)
        } else {
            append(code, font: .monospacedSystemFont(ofSize: size, weight: .regular), color: style.codeTextColor, paragraph: paragraph)
        }
        sourceMap?.record(position, in: content, from: start, codeBlock: true)
        append("\n", font: .monospacedSystemFont(ofSize: size, weight: .regular), color: style.codeTextColor, paragraph: paragraph)
    }

    private func appendFlowchart(_ diagram: MermaidFlowchart, paragraph: NSMutableParagraphStyle,
                                 position: AttributedString.MarkdownSourcePosition?) {
        let table = NSTextTable()
        table.numberOfColumns = 1
        table.setValue(100, type: .percentageValueType, for: .width)
        paragraph.alignment = .center
        let font = NSFont.systemFont(ofSize: style.bodyFontSize, weight: .medium)
        for (index, node) in diagram.steps.enumerated() {
            if index > 0 {
                paragraph.textBlocks = [blockCell(table: table, row: index * 2 - 1, column: 0,
                                                  background: .clear, padding: 2)]
                append("↓\n", font: font, color: style.accentColor, paragraph: paragraph)
            }
            let box = blockCell(table: table, row: index * 2, column: 0, background: style.codeBackground, padding: 8)
            box.setWidth(1, type: .absoluteValueType, for: .border)
            box.setBorderColor(NSColor(style.borderColor))
            paragraph.textBlocks = [box]
            let start = content.length
            append(node.label + "\n", font: font, color: style.bodyColor, paragraph: paragraph)
            sourceMap?.recordDiagramLabel(node, in: position, at: start)
        }
    }

    private func tableCell(column: Int, components: [PresentationIntent.IntentType]) -> NSTextTableBlock? {
        guard let tableIntent = components.last, case .table(let columns) = tableIntent.kind,
              let rowIntent = components.dropFirst().first else { return nil }
        let row: Int
        switch rowIntent.kind {
        case .tableHeaderRow: row = 0
        case .tableRow(let number): row = number
        default: return nil
        }
        let table = tables[tableIntent.identity] ?? NSTextTable()
        table.numberOfColumns = columns.count
        table.collapsesBorders = true
        tables[tableIntent.identity] = table
        let cell = blockCell(table: table, row: row, column: column, background: style.tableHeaderBackground, padding: 7)
        cell.setWidth(0.5, type: .absoluteValueType, for: .border)
        cell.setBorderColor(NSColor(style.borderColor))
        return cell
    }

    private func blockCell(table: NSTextTable, row: Int, column: Int, background: Color, padding: CGFloat) -> NSTextTableBlock {
        let cell = NSTextTableBlock(table: table, startingRow: row, rowSpan: 1, startingColumn: column, columnSpan: 1)
        cell.backgroundColor = NSColor(background)
        cell.setWidth(padding, type: .absoluteValueType, for: .padding)
        if row == 0, content.length > 0 {
            cell.setWidth(style.blockSpacing, type: .absoluteValueType, for: .margin, edge: .minY)
        }
        return cell
    }

    private func quoteBlock(identity: Int) -> NSTextTableBlock {
        if let block = quoteBlocks[identity] { return block }
        let table = NSTextTable()
        table.numberOfColumns = 1
        let block = blockCell(table: table, row: 0, column: 0, background: .clear, padding: 0)
        block.setWidth(3, type: .absoluteValueType, for: .border, edge: .minX)
        block.setBorderColor(NSColor(style.accentColor), for: .minX)
        block.setWidth(10, type: .absoluteValueType, for: .padding, edge: .minX)
        quoteBlocks[identity] = block
        return block
    }

    private func appendImage(url: URL, alt: String, paragraph: NSParagraphStyle) {
        let attachment = NSTextAttachment()
        let description = alt.isEmpty ? url.lastPathComponent : alt
        if compactImagePlaceholder, let icon = NSImage(systemSymbolName: "photo", accessibilityDescription: description) {
            attachment.attachmentCell = NSTextAttachmentCell(imageCell: icon)
        } else {
            attachment.attachmentCell = NSTextAttachmentCell(textCell: description)
        }
        let text = NSMutableAttributedString(attachment: attachment)
        let range = NSRange(location: content.length, length: text.length)
        text.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: text.length))
        content.append(text)
        images.append(ImageRequest(url: resolve(url), range: range))
    }

    private func append(_ text: String, font: NSFont, color: Color, paragraph: NSParagraphStyle) {
        content.append(NSAttributedString(string: text, attributes: [
            .font: font, .foregroundColor: NSColor(color), .paragraphStyle: paragraph
        ]))
    }

    private func resolve(_ url: URL) -> URL {
        if url.scheme != nil { return url.absoluteURL }
        if let baseURL, let resolved = URL(string: url.relativeString, relativeTo: baseURL) { return resolved.absoluteURL }
        let fileURL = URL(fileURLWithPath: url.path)
        var components = URLComponents(url: fileURL, resolvingAgainstBaseURL: true)
        components?.fragment = url.fragment
        return components?.url ?? fileURL
    }

    private static func htmlImage(_ text: String) -> (url: URL, alt: String)? {
        guard let tag = text.wholeMatch(of: #/(?is)\s*<img\b(?<attributes>.*?)\/?>\s*/#) else { return nil }
        let attributes = tag.attributes.matches(of: #/(?i)\s(?<name>src|alt)\s*=\s*(?:"(?<double>[^"]*)"|'(?<single>[^']*)'|(?<unquoted>[^\s>]+))/#)
        var source: String?
        var alt: String?
        for match in attributes {
            let value = match.double ?? match.single ?? match.unquoted
            if match.name.lowercased() == "src" { source = value.map(String.init) }
            else { alt = value.map(String.init) }
        }
        guard let source, !source.isEmpty, let url = URL(string: source) else { return nil }
        return (url, alt ?? "")
    }
}

private final class MarkdownImageCell: NSTextAttachmentCell {
    private let imageSize: NSSize
    private let previewHeight: CGFloat?
    let sourceURL: URL?

    init(image: NSImage, previewHeight: CGFloat?, sourceURL: URL?) {
        imageSize = image.size
        self.previewHeight = previewHeight
        self.sourceURL = sourceURL
        super.init(imageCell: image)
    }

    required init(coder: NSCoder) {
        imageSize = .zero
        previewHeight = nil
        sourceURL = nil
        super.init(coder: coder)
    }

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView?) {
        // TextKit sizes the glyph with cellFrame, but the default cell draws the image at its original size.
        image?.draw(in: cellFrame, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }

    override nonisolated func cellFrame(
        for textContainer: NSTextContainer,
        proposedLineFragment lineFrag: NSRect,
        glyphPosition position: NSPoint,
        characterIndex charIndex: Int
    ) -> NSRect {
        guard imageSize.width > 0, imageSize.height > 0 else {
            return super.cellFrame(for: textContainer, proposedLineFragment: lineFrag,
                                   glyphPosition: position, characterIndex: charIndex)
        }
        let widthScale = max(1, lineFrag.width - position.x) / imageSize.width
        let heightScale = previewHeight.map { $0 / imageSize.height } ?? 1
        let scale = min(1, widthScale, heightScale)
        return NSRect(x: 0, y: 0, width: imageSize.width * scale, height: imageSize.height * scale)
    }
}
#endif
