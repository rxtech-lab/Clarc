import Foundation

/// Matches configured server names in the plain-text draft used by editors and agent runtimes.
public struct MCPServerMentions: Sendable {
    private let pattern: NSRegularExpression?

    public init(names: [String], chatMentions: Bool = false) {
        let alternatives = Set(names).filter { !$0.isEmpty }.sorted { $0.count > $1.count }
            .map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|")
        if chatMentions {
            pattern = alternatives.isEmpty ? nil : try? NSRegularExpression(
                pattern: #"(?<![\p{L}\p{N}_.+-])@(?:"# + alternatives + #")(?![\p{L}\p{N}_-])"#,
                options: .caseInsensitive
            )
            return
        }
        pattern = alternatives.isEmpty ? nil : try? NSRegularExpression(
            pattern: #"(?<!\S)@(?:"# + alternatives + #")(?=[.,:;!?]?(?:\s|$))"#
        )
    }

    /// UTF-16 ranges include the leading @ and exclude trailing punctuation.
    public func ranges(in text: String) -> [NSRange] {
        guard let pattern, text.contains("@") else { return [] }
        return pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).map(\.range)
    }
}
