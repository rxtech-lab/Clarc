import Foundation

/// A comment on selected implementation-plan text, held with the debate draft
/// until the user sends them together. Desktop and mobile share the format so
/// the debate receives the same message from either device.
public nonisolated struct PlanSelectionComment: Identifiable, Equatable, Sendable {
    public let id: UUID
    public var quote: String
    public var lines: ClosedRange<Int>?
    public var versionNumber: Int?
    public var comment: String

    public init(id: UUID = UUID(), quote: String, lines: ClosedRange<Int>?, versionNumber: Int?, comment: String) {
        self.id = id
        self.quote = quote.trimmingCharacters(in: .whitespacesAndNewlines)
        self.lines = lines
        self.versionNumber = versionNumber
        self.comment = comment.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// One-based source lines covered by a UTF-16 range of the plan Markdown.
    public static func lines(for range: NSRange?, in markdown: String) -> ClosedRange<Int>? {
        let source = markdown as NSString
        guard let range, range.location != NSNotFound, NSMaxRange(range) <= source.length else { return nil }
        let newline = UInt16(UInt8(ascii: "\n"))
        let start = 1 + source.substring(to: range.location).utf16.count { $0 == newline }
        var body = Substring(source.substring(with: range))
        while body.last?.isNewline == true { body = body.dropLast() }
        return start...(start + body.utf16.count { $0 == newline })
    }

    /// The comment as sent to the debate. Agent-facing text stays in English.
    public var markdown: String {
        var heading = switch lines {
        case let lines? where lines.count == 1: "Line \(lines.lowerBound)"
        case let lines?: "Lines \(lines.lowerBound)–\(lines.upperBound)"
        case nil: "Selected text"
        }
        if let versionNumber { heading += " (v\(versionNumber))" }
        let quoted = quote.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.isEmpty ? ">" : "> \($0)" }
            .joined(separator: "\n")
        return "**\(heading)**\n\(quoted)\n\n\(comment)"
    }

    /// Combines queued comments with the typed draft into one debate message.
    public static func message(_ comments: [PlanSelectionComment], draft: String) -> String {
        let draft = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !comments.isEmpty else { return draft }
        let heading = comments.count == 1 ? "Comment on the plan:" : "Comments on the plan:"
        var parts = [heading] + comments.map(\.markdown)
        if !draft.isEmpty { parts.append(draft) }
        return parts.joined(separator: "\n\n")
    }
}

/// A top-level passage of plan Markdown that can be rendered and commented on
/// by itself. Fenced code stays whole, and a list stays in one passage so its
/// numbering renders correctly.
public nonisolated struct PlanMarkdownBlock: Identifiable, Equatable, Sendable {
    /// UTF-16 range of the passage in the full plan Markdown.
    public let range: NSRange
    public let markdown: String
    public var id: Int { range.location }

    public init(range: NSRange, markdown: String) {
        self.range = range
        self.markdown = markdown
    }

    public static func split(_ markdown: String) -> [PlanMarkdownBlock] {
        let source = markdown as NSString
        var blocks: [(range: NSRange, isList: Bool)] = []
        var current: NSRange?
        var currentIsList = false
        var fence: (marker: Character, length: Int, isVisual: Bool)?
        var location = 0

        func close() {
            guard let range = current else { return }
            blocks.append((range, currentIsList))
            current = nil
        }

        while location < source.length {
            let lineRange = source.lineRange(for: NSRange(location: location, length: 0))
            let line = source.substring(with: lineRange)
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            location = NSMaxRange(lineRange)

            if let open = fence {
                current = current.map { NSUnionRange($0, lineRange) } ?? lineRange
                if trimmed.count >= open.length, trimmed.allSatisfy({ $0 == open.marker }) {
                    fence = nil
                    if open.isVisual { close() }
                }
                continue
            }
            if trimmed.isEmpty {
                close()
                continue
            }
            let indented = line.first == " " || line.first == "\t"
            // A storyboard or design studio block renders as its own preview.
            let isVisual = !indented && PlanVisualBlock.opening(trimmed) != nil
            if isVisual { close() }
            if current == nil {
                // A passage indented under a list item, or the next item of the
                // same list, continues that list.
                if let last = blocks.last, last.isList, indented || isListItem(trimmed) {
                    blocks.removeLast()
                    current = last.range
                    currentIsList = true
                } else {
                    currentIsList = isListItem(trimmed)
                }
            }
            current = current.map { NSUnionRange($0, lineRange) } ?? lineRange
            if let marker = trimmed.first, marker == "`" || marker == "~" {
                let length = trimmed.prefix { $0 == marker }.count
                if length >= 3 { fence = (marker, length, isVisual) }
            }
        }
        close()

        return blocks.compactMap { block in
            var range = block.range
            // Leave the trailing newline out of the passage.
            while range.length > 0, let scalar = UnicodeScalar(source.character(at: NSMaxRange(range) - 1)),
                  CharacterSet.newlines.contains(scalar) {
                range.length -= 1
            }
            guard range.length > 0 else { return nil }
            return PlanMarkdownBlock(range: range, markdown: source.substring(with: range))
        }
    }

    private static func isListItem(_ line: String) -> Bool {
        if let first = line.first, "-*+".contains(first), line.dropFirst().first == " " { return true }
        let digits = line.prefix { $0.isNumber }
        guard !digits.isEmpty, digits.count <= 9 else { return false }
        let rest = line.dropFirst(digits.count)
        return (rest.first == "." || rest.first == ")") && rest.dropFirst().first == " "
    }
}
