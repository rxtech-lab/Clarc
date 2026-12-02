import Foundation

/// A client directive an agent writes into its Markdown with the generic
/// directive syntax, `::name[label]{key="value"}`, at the start of a line.
///
/// Codex's computer-use plugin closes each browser or app activity with a
/// standalone `::browser-complete{title="Saved the profile photo"}` message.
/// Clients that don't support a directive show its raw syntax, so RxCode
/// parses the directives it renders out of assistant text.
public struct AgentDirective: Equatable, Sendable {
    public let name: String
    public let label: String?
    public let attributes: [String: String]
    /// The directive exactly as written.
    public let source: String

    public init(name: String, label: String? = nil, attributes: [String: String] = [:], source: String) {
        self.name = name
        self.label = label
        self.attributes = attributes
        self.source = source
    }

    /// Directive names RxCode renders. Any other directive stays visible as text,
    /// so content RxCode does not understand is never hidden.
    static let renderedNames: Set<String> = ["browser-complete"]

    /// True when the directive closes the agent's current browser or computer-use
    /// activity; `title` then describes the observed outcome.
    public var isActivityCompletion: Bool { name == "browser-complete" }

    /// The `title` attribute, then the label, when either has visible text.
    public var title: String? {
        for candidate in [attributes["title"], label] {
            if let text = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                return text
            }
        }
        return nil
    }
}

public enum AgentDirectiveSegment: Equatable, Sendable {
    case text(String)
    case directive(AgentDirective)
}

extension AgentDirective {
    /// Splits Markdown into text and the directives RxCode renders.
    ///
    /// A directive must start a line (after at most three spaces) outside fenced
    /// code. Text after its closing brace on the same line starts a new text
    /// segment, because a client can receive the agent's next message without a
    /// line break. A directive still arriving at the end of the text is omitted.
    public static func segments(in text: String) -> [AgentDirectiveSegment] {
        guard text.contains("::") else { return text.isEmpty ? [] : [.text(text)] }

        var segments: [AgentDirectiveSegment] = []
        var buffer = ""
        var fence: Fence?
        var lineStart = text.startIndex
        var remainder: Substring?

        func flushText() {
            guard !buffer.isEmpty else { return }
            segments.append(.text(buffer))
            buffer = ""
        }

        while true {
            let line: Substring
            if let pending = remainder {
                line = pending
                remainder = nil
            } else if lineStart < text.endIndex {
                let lineEnd = text[lineStart...].firstIndex(where: \.isNewline).map { text.index(after: $0) }
                    ?? text.endIndex
                line = text[lineStart..<lineEnd]
                lineStart = lineEnd
            } else {
                break
            }

            if let open = fence {
                if open.isClosed(by: line) { fence = nil }
                buffer += line
                continue
            }
            if let opened = Fence(opening: line) {
                fence = opened
                buffer += line
                continue
            }

            switch match(line) {
            case .directive(let directive, let rest):
                flushText()
                segments.append(.directive(directive))
                let content = rest.drop { $0 == " " || $0 == "\t" }
                if !content.allSatisfy(\.isWhitespace) { remainder = content }
            case .incomplete:
                break
            case .none:
                buffer += line
            }
        }
        flushText()
        return segments
    }

    // MARK: - Parsing

    private struct Fence {
        let marker: Character
        let count: Int

        init?(opening line: Substring) {
            guard let body = Self.body(of: line), let marker = body.first, marker == "`" || marker == "~" else {
                return nil
            }
            let count = body.prefix { $0 == marker }.count
            // A backtick fence's info string cannot contain backticks (that is inline code).
            guard count >= 3, marker == "~" || !body.dropFirst(count).contains("`") else { return nil }
            self.marker = marker
            self.count = count
        }

        func isClosed(by line: Substring) -> Bool {
            guard let body = Self.body(of: line) else { return false }
            let run = body.prefix { $0 == marker }.count
            return run >= count && body.dropFirst(run).allSatisfy(\.isWhitespace)
        }

        /// The line without up to three spaces of indentation; four or more make it indented code.
        private static func body(of line: Substring) -> Substring? {
            let indent = line.prefix { $0 == " " }.count
            return indent <= 3 ? line.dropFirst(indent) : nil
        }
    }

    private enum LineMatch {
        case directive(AgentDirective, rest: Substring)
        /// The text ends inside a directive RxCode renders.
        case incomplete
        case none
    }

    private enum Part<Value> {
        case value(Value)
        case incomplete
        case invalid
    }

    /// Matches a rendered directive at the start of `line`, which includes its line break.
    /// Only the text's last line can end without one, so reaching the end means the
    /// directive is still arriving.
    private static func match(_ line: Substring) -> LineMatch {
        let indent = line.prefix { $0 == " " }.count
        guard indent <= 3 else { return .none }
        let start = line.index(line.startIndex, offsetBy: indent)
        guard line[start...].hasPrefix("::") else { return .none }

        var index = line.index(start, offsetBy: 2)
        let nameStart = index
        while index < line.endIndex, isNameCharacter(line[index]) {
            index = line.index(after: index)
        }
        let name = String(line[nameStart..<index])
        guard index < line.endIndex else {
            return renderedNames.contains { $0.hasPrefix(name) } ? .incomplete : .none
        }
        guard renderedNames.contains(name) else { return .none }

        var label: String?
        var attributes: [String: String]?
        if line[index] == "[" {
            switch parseLabel(line, from: &index) {
            case .value(let text): label = text
            case .incomplete: return .incomplete
            case .invalid: return .none
            }
        }
        if index < line.endIndex, line[index] == "{" {
            switch parseAttributes(line, from: &index) {
            case .value(let parsed): attributes = parsed
            case .incomplete: return .incomplete
            case .invalid: return .none
            }
        }
        // A bare `::name` line is too likely to be prose.
        guard label != nil || attributes != nil else { return .none }

        let directive = AgentDirective(
            name: name,
            label: label,
            attributes: attributes ?? [:],
            source: String(line[start..<index])
        )
        return .directive(directive, rest: line[index...])
    }

    private static func isNameCharacter(_ character: Character) -> Bool {
        character.isASCII && (character.isLetter || character.isNumber || character == "-" || character == "_")
    }

    /// Parses `[label]` starting at its opening bracket. Brackets may nest.
    private static func parseLabel(_ line: Substring, from index: inout Substring.Index) -> Part<String> {
        var depth = 0
        var cursor = index
        var text = ""
        while cursor < line.endIndex {
            let character = line[cursor]
            if character.isNewline { return .invalid }
            if character == "\\" {
                let next = line.index(after: cursor)
                guard next < line.endIndex else { return .incomplete }
                if line[next].isNewline { return .invalid }
                text.append(line[next])
                cursor = line.index(after: next)
                continue
            }
            if character == "[" {
                depth += 1
                if depth == 1 {
                    cursor = line.index(after: cursor)
                    continue
                }
            } else if character == "]" {
                depth -= 1
                if depth == 0 {
                    index = line.index(after: cursor)
                    return .value(text)
                }
            }
            text.append(character)
            cursor = line.index(after: cursor)
        }
        return .incomplete
    }

    /// Parses `{…}` starting at its opening brace: `key="value"`, `key='value'`,
    /// `key=value`, a bare `key`, `#id` and `.class`, separated by whitespace.
    private static func parseAttributes(_ line: Substring, from index: inout Substring.Index) -> Part<[String: String]> {
        var attributes: [String: String] = [:]
        var classes: [String] = []
        var cursor = line.index(after: index)

        func isSpace(_ position: Substring.Index) -> Bool {
            line[position] == " " || line[position] == "\t"
        }

        func skipSpaces() {
            while cursor < line.endIndex, isSpace(cursor) {
                cursor = line.index(after: cursor)
            }
        }

        /// Reads an unquoted value or the name in an `#id`/`.class` shortcut.
        func readBareValue() -> Part<String> {
            let valueStart = cursor
            while cursor < line.endIndex, !isSpace(cursor), line[cursor] != "}" {
                let character = line[cursor]
                if character.isNewline || "\"'=<>`".contains(character) { return .invalid }
                cursor = line.index(after: cursor)
            }
            guard cursor < line.endIndex else { return .incomplete }
            return cursor == valueStart ? .invalid : .value(String(line[valueStart..<cursor]))
        }

        func readQuotedValue() -> Part<String> {
            let quote = line[cursor]
            cursor = line.index(after: cursor)
            var value = ""
            while cursor < line.endIndex {
                let character = line[cursor]
                if character.isNewline { return .invalid }
                if character == quote {
                    cursor = line.index(after: cursor)
                    return .value(value)
                }
                if character == "\\" {
                    let next = line.index(after: cursor)
                    guard next < line.endIndex else { return .incomplete }
                    if line[next] == quote || line[next] == "\\" {
                        value.append(line[next])
                        cursor = line.index(after: next)
                        continue
                    }
                }
                value.append(character)
                cursor = line.index(after: cursor)
            }
            return .incomplete
        }

        while true {
            skipSpaces()
            guard cursor < line.endIndex else { return .incomplete }
            let character = line[cursor]
            if character == "}" {
                index = line.index(after: cursor)
                if !classes.isEmpty { attributes["class"] = classes.joined(separator: " ") }
                return .value(attributes)
            }

            if character == "#" || character == "." {
                cursor = line.index(after: cursor)
                switch readBareValue() {
                case .value(let value):
                    if character == "#" { attributes["id"] = value } else { classes.append(value) }
                case .incomplete: return .incomplete
                case .invalid: return .invalid
                }
            } else {
                guard character.isASCII, character.isLetter || character == "_" || character == ":" else {
                    return .invalid
                }
                let keyStart = cursor
                while cursor < line.endIndex {
                    let next = line[cursor]
                    guard next.isASCII, next.isLetter || next.isNumber || "_.:-".contains(next) else { break }
                    cursor = line.index(after: cursor)
                }
                let key = String(line[keyStart..<cursor])

                var equals = cursor
                while equals < line.endIndex, isSpace(equals) {
                    equals = line.index(after: equals)
                }
                guard equals < line.endIndex else { return .incomplete }
                if line[equals] == "=" {
                    cursor = line.index(after: equals)
                    skipSpaces()
                    guard cursor < line.endIndex else { return .incomplete }
                    let quoted = line[cursor] == "\"" || line[cursor] == "'"
                    switch quoted ? readQuotedValue() : readBareValue() {
                    case .value(let value): attributes[key] = value
                    case .incomplete: return .incomplete
                    case .invalid: return .invalid
                    }
                } else {
                    // A bare key is a boolean attribute.
                    attributes[key] = ""
                }
            }

            // Attributes are separated by whitespace or end at the closing brace.
            guard cursor < line.endIndex else { return .incomplete }
            guard isSpace(cursor) || line[cursor] == "}" else { return .invalid }
        }
    }
}
