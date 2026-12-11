import Foundation
import RxCodeCore
import SwiftUI

/// Finds images that sit next to each other in Markdown, so a thread can show
/// them as one swipeable stack instead of a long column of pictures.
///
/// A group is two or more images on lines that hold nothing but images, with
/// at most blank lines between them. Images in code, lists, tables or running
/// text stay where they are.
public nonisolated enum MarkdownImageStacks {
    public enum Segment: Equatable {
        case markdown(String)
        case images([AttachmentInfo])
    }

    /// The text split around its image groups. Text without a group comes back
    /// as one Markdown segment.
    public static func segments(in text: String) -> [Segment] {
        // Most text has no images; skip the scan.
        guard text.contains("![") else { return [.markdown(text)] }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        var segments: [Segment] = []
        var markdown: [Substring] = []
        var group: [AttachmentInfo] = []
        var groupLines: [Substring] = []
        // Blank lines after the group's last image, which go back to the text if it ends.
        var trailingBlanks: [Substring] = []
        var inFence = false

        func flushMarkdown() {
            let joined = markdown.joined(separator: "\n")
            if !joined.allSatisfy(\.isWhitespace) { segments.append(.markdown(joined)) }
            markdown = []
        }

        func closeGroup() {
            if group.count >= 2 {
                flushMarkdown()
                segments.append(.images(group))
            } else {
                markdown += groupLines
            }
            markdown += trailingBlanks
            group = []
            groupLines = []
            trailingBlanks = []
        }

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                closeGroup()
                inFence.toggle()
                markdown.append(line)
                continue
            }
            if inFence {
                markdown.append(line)
                continue
            }
            if trimmed.isEmpty, !groupLines.isEmpty {
                trailingBlanks.append(line)
                continue
            }
            if let images = imageLine(line) {
                groupLines += trailingBlanks
                trailingBlanks = []
                groupLines.append(line)
                group += images
                continue
            }
            closeGroup()
            markdown.append(line)
        }
        closeGroup()
        flushMarkdown()
        return segments.isEmpty ? [.markdown(text)] : segments
    }

    /// Paths of the images that `segments(in:)` puts in stacks.
    public static func stackedImagePaths(in text: String) -> [String] {
        segments(in: text).flatMap { segment -> [String] in
            if case .images(let images) = segment { return images.map(\.path) }
            return []
        }
    }

    private static let imagePattern = try! NSRegularExpression(
        pattern: #"!\[([^\]\n]*)\]\(\s*(?:<([^>\n]+)>|([^\s)]+))(?:\s+(?:"[^"\n]*"|'[^'\n]*'))?\s*\)"#
    )

    /// The images of a line that holds only images, or `nil`.
    static func imageLine(_ line: Substring) -> [AttachmentInfo]? {
        // Four spaces of indent make a code block.
        guard !line.hasPrefix("    "), !line.hasPrefix("\t") else { return nil }
        let text = String(line)
        let ns = text as NSString
        let matches = imagePattern.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return nil }
        var images: [AttachmentInfo] = []
        var cursor = 0
        for match in matches {
            let gap = ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            guard gap.allSatisfy(\.isWhitespace) else { return nil }
            cursor = match.range.location + match.range.length
            let alt = ns.substring(with: match.range(at: 1))
            let sourceRange = match.range(at: 2).location != NSNotFound ? match.range(at: 2) : match.range(at: 3)
            guard let path = imagePath(ns.substring(with: sourceRange)) else { return nil }
            let name = alt.isEmpty ? (path as NSString).lastPathComponent : alt
            images.append(AttachmentInfo(name: name, path: path, type: "image"))
        }
        guard ns.substring(from: cursor).allSatisfy(\.isWhitespace) else { return nil }
        return images
    }

    /// A web address, or a file path the way `localChatImagePaths` spells it.
    /// Relative paths and other schemes stay in the text.
    static func imagePath(_ source: String) -> String? {
        if let url = URL(string: source), let scheme = url.scheme?.lowercased() {
            switch scheme {
            case "http", "https": return url.absoluteString
            case "file": return url.path
            default: return nil
            }
        }
        let decoded = source.removingPercentEncoding ?? source
        if decoded.hasPrefix("/") { return decoded }
        if decoded.hasPrefix("~") { return (decoded as NSString).expandingTildeInPath }
        return nil
    }

    static func isRemote(_ path: String) -> Bool {
        path.hasPrefix("https://") || path.hasPrefix("http://")
    }
}

extension EnvironmentValues {
    /// Draws a photo of the message in a thread when the host loads photos
    /// itself, like the phone; `nil` reads the file on this device.
    @Entry public var chatImagePreview: ((String) -> AnyView)? = nil
}

/// Assistant Markdown with groups of adjacent images drawn as photo stacks.
/// Text without a group renders exactly like `MarkdownContentView`.
struct ChatMarkdownWithImageStacks<Content: View>: View {
    @Environment(\.chatImagePreview) private var imagePreview
    let text: String
    let message: ChatMessage
    @ViewBuilder let markdown: (String) -> Content

    var body: some View {
        let segments = MarkdownImageStacks.segments(in: text)
        if segments.count == 1, case .markdown(let only) = segments[0] {
            markdown(only)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
                    switch segment {
                    case .markdown(let part):
                        markdown(part)
                    case .images(let images):
                        AgentImageStack(images: images.map { AgentConversationPhoto(message: message, attachment: $0) },
                                        isOutgoing: false, reactions: [:], actions: nil,
                                        imagePreview: imagePreview.map { preview in { _, path in preview(path) } })
                            // Line the top card up with the text; the cards behind fan into the margin.
                            .padding(.leading, -AgentBubbleMetrics.tailWidth)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
    }
}
