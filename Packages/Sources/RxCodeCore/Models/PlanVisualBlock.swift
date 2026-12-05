import Foundation

/// A fenced block the planning agent adds where a visual belongs in the plan:
///
///     ~~~storyboard
///     1. The shopper opens the cart.
///     ~~~
///
/// RxCode shows a preview and a button in its place. Tildes let the block sit
/// inside a reviewer's backtick-fenced suggestion; backticks work too.
public nonisolated struct PlanVisualBlock: Equatable, Sendable {
    public enum Kind: String, CaseIterable, Sendable {
        case storyboard
        case designStudio = "design-studio"

        /// The example the planning agent copies.
        public func fenced(_ content: String) -> String { "~~~\(rawValue)\n\(content)\n~~~" }
    }

    public let kind: Kind
    /// UTF-16 range of the whole block in the plan Markdown, including its fences.
    public let range: NSRange
    public let content: String

    /// The numbered or bulleted scenes, in order. Text without list markers is a brief for the agent.
    public var scenes: [String] {
        var scenes: [String] = []
        for line in content.components(separatedBy: .newlines) {
            let text = line.trimmingCharacters(in: .whitespaces)
            if let marker = text.prefixMatch(of: #/(?:\d+[.)]|[-*+])\s+/#) {
                scenes.append(String(text[marker.range.upperBound...]))
            } else if !text.isEmpty, !scenes.isEmpty {
                scenes[scenes.count - 1] += " " + text
            }
        }
        return scenes
    }

    /// The kind opened by a fence line such as `~~~storyboard`.
    public static func opening(_ line: String) -> Kind? {
        let text = line.trimmingCharacters(in: .whitespaces)
        guard let marker = text.first, marker == "`" || marker == "~" else { return nil }
        let fence = text.prefix { $0 == marker }
        guard fence.count >= 3 else { return nil }
        return Kind(rawValue: text.dropFirst(fence.count).trimmingCharacters(in: .whitespaces).lowercased())
    }

    /// The first block of each kind. Blocks quoted inside other fences are samples and stay literal.
    /// A block that is still streaming runs to the end of the text.
    public static func find(in markdown: String) -> [PlanVisualBlock] {
        guard Kind.allCases.contains(where: { markdown.range(of: $0.rawValue, options: .caseInsensitive) != nil }) else { return [] }
        let source = markdown as NSString
        var blocks: [PlanVisualBlock] = []
        var open: (marker: Character, length: Int, kind: Kind?, start: Int, body: Int)?
        var location = 0

        func close(_ fence: (marker: Character, length: Int, kind: Kind?, start: Int, body: Int), body end: Int, end blockEnd: Int) {
            guard let kind = fence.kind, !blocks.contains(where: { $0.kind == kind }) else { return }
            let content = source.substring(with: NSRange(location: fence.body, length: end - fence.body))
            blocks.append(.init(kind: kind, range: NSRange(location: fence.start, length: blockEnd - fence.start),
                                content: content.trimmingCharacters(in: .whitespacesAndNewlines)))
        }

        while location < source.length {
            let lineRange = source.lineRange(for: NSRange(location: location, length: 0))
            location = NSMaxRange(lineRange)
            let line = source.substring(with: lineRange)
            let text = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if let fence = open {
                if text.count >= fence.length, text.allSatisfy({ $0 == fence.marker }) {
                    close(fence, body: lineRange.location, end: location)
                    open = nil
                }
                continue
            }
            // Four spaces or a tab make indented code.
            guard !line.hasPrefix("    "), !line.hasPrefix("\t"), let marker = text.first, marker == "`" || marker == "~" else { continue }
            let length = text.prefix { $0 == marker }.count
            guard length >= 3, marker == "~" || !text.dropFirst(length).contains("`") else { continue }
            open = (marker, length, opening(text), lineRange.location, location)
        }
        if let open { close(open, body: source.length, end: source.length) }
        return blocks
    }

    public static func first(_ kind: Kind, in markdown: String) -> PlanVisualBlock? {
        find(in: markdown).first { $0.kind == kind }
    }

    /// Rewrites blocks for readers without the interactive preview. Return nil to keep a block.
    public static func replacing(in markdown: String, with replacement: (PlanVisualBlock) -> String?) -> String {
        let result = NSMutableString(string: markdown)
        for block in find(in: markdown).reversed() {
            guard let text = replacement(block) else { continue }
            result.replaceCharacters(in: block.range, with: text.isEmpty ? "" : text + "\n")
        }
        return result as String
    }
}

/// Plan Markdown divided around its visual blocks, in reading order.
public nonisolated enum PlanDocumentSegment: Equatable, Sendable {
    case text(NSRange)
    case visual(PlanVisualBlock)

    public static func split(_ markdown: String) -> [PlanDocumentSegment] {
        let source = markdown as NSString
        var segments: [PlanDocumentSegment] = []
        var start = 0
        func appendText(to end: Int) {
            let range = NSRange(location: start, length: end - start)
            if !source.substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { segments.append(.text(range)) }
        }
        for block in PlanVisualBlock.find(in: markdown) {
            appendText(to: block.range.location)
            segments.append(.visual(block))
            start = NSMaxRange(block.range)
        }
        appendText(to: source.length)
        return segments
    }
}
