import AgentMarkdownUI
import SwiftUI
import RxCodeCore
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - Layout

public nonisolated struct AgentBubbleReactions: Equatable, Sendable {
    var user: AgentTapback?
    var agent: AgentTapback?

    var isEmpty: Bool { user == nil && agent == nil }

    var accessibilityDescription: String {
        let userLabel = user.map { String(localized: "You: \(String(localized: $0.accessibilityName))") }
        let agentLabel = agent.map { String(localized: "Agent: \(String(localized: $0.accessibilityName))") }
        return [userLabel, agentLabel].compactMap { $0 }.joined(separator: ", ")
    }
}

/// Where a message sits in an agent conversation, used to draw it the way a
/// messaging app does: consecutive messages from one sender stack tightly and
/// only the last bubble of the run gets a tail.
public nonisolated struct AgentBubbleLayout: Equatable, Sendable {
    /// First message from this sender after the other one spoke (or after a
    /// timestamp header). Adds the gap between senders.
    public var startsRun: Bool
    /// Last message from this sender before the other one speaks.
    public var endsRun: Bool
    /// Centered time shown above the message after a long pause.
    public var timestamp: Date?
    /// Received tapbacks, keyed by `AgentMessageMarkup.key` of the bubble text.
    public var reactions: [String: AgentBubbleReactions]

    var receivedTapback: AgentTapbackDelivery?

    public init(startsRun: Bool = true, endsRun: Bool = true, timestamp: Date? = nil, reactions: [String: AgentBubbleReactions] = [:]) {
        self.startsRun = startsRun
        self.endsRun = endsRun
        self.timestamp = timestamp
        self.reactions = reactions
    }

    /// A pause this long between two messages shows the time again.
    public static let timestampGap: TimeInterval = 60 * 60
}

nonisolated struct AgentTapbackDelivery: Equatable, Sendable {
    let messageID: UUID
    let timestamp: Date
}

extension ChatTranscriptListItem {
    /// Recomputes run grouping and timestamp headers across every message row
    /// of an agent conversation. Hosts that assemble a transcript from several
    /// pieces (settled and live rows) call this on the combined list.
    public static func applyingAgentLayout(_ items: [ChatTranscriptListItem]) -> [ChatTranscriptListItem] {
        let messageIndices = items.indices.filter {
            if case .message = items[$0].kind { return true }
            return false
        }
        guard !messageIndices.isEmpty else { return items }
        var result = items
        var previous: ChatMessage?
        var layouts: [AgentBubbleLayout] = []
        for index in messageIndices {
            guard case .message(let message) = items[index].kind else { continue }
            let showsTime = previous.map { message.timestamp.timeIntervalSince($0.timestamp) >= AgentBubbleLayout.timestampGap } ?? true
            let startsRun = showsTime || previous.map { $0.role != message.role } ?? true
            var layout = items[index].agentLayout ?? AgentBubbleLayout()
            layout.startsRun = startsRun
            layout.endsRun = true
            layout.timestamp = showsTime ? message.timestamp : nil
            layouts.append(layout)
            previous = message
        }
        for offset in layouts.indices.dropLast() where !layouts[offset + 1].startsRun {
            layouts[offset].endsRun = false
        }
        for (offset, index) in messageIndices.enumerated() {
            result[index].agentLayout = layouts[offset]
        }
        return result
    }

    /// Whether an agent conversation shows the typing bubble: the agent is
    /// working, but no reply text is arriving yet (it is thinking or running
    /// tools, which the conversation doesn't show).
    @MainActor public static func agentShowsTyping(messages: [ChatMessage], isStreaming: Bool) -> Bool {
        guard isStreaming else { return false }
        guard let last = messages.last, last.role == .assistant, last.isStreaming else { return true }
        guard let block = last.blocks.last else { return true }
        return !(block.isText && block.text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
    }

    /// Accessory id of the typing bubble.
    public static let agentTypingAccessoryID = "agent-typing"

    /// Drops tapback messages from an agent conversation and returns the
    /// reactions on earlier bubbles by message id, bubble key, and sender.
    @MainActor static func foldingTapbacks(_ messages: [ChatMessage]) -> (messages: [ChatMessage], reactions: [UUID: [String: AgentBubbleReactions]], deliveries: [UUID: AgentTapbackDelivery]) {
        var kept: [ChatMessage] = []
        var reactions: [UUID: [String: AgentBubbleReactions]] = [:]
        var deliveries: [UUID: AgentTapbackDelivery] = [:]
        for var message in messages {
            if message.role == .assistant, !message.isError,
               let block = message.blocks.firstIndex(where: { $0.text?.isEmpty == false }),
               let text = message.blocks[block].text, text.hasPrefix(AgentMessageMarkup.tapbackPrefix) {
                let parts = text.components(separatedBy: "\n\n")
                if let tapback = AgentMessageMarkup.parseTapback(parts[0].trimmingCharacters(in: .whitespacesAndNewlines)),
                   !tapback.quote.isEmpty,
                   let target = kept.last(where: { candidate in
                       guard candidate.role == .user else { return false }
                       let displayed = ChatSession.extractDisplayedContent(from: candidate.content)
                       let body = AgentMessageMarkup.parseReply(displayed.text).text
                       return AgentMessageMarkup.quote(body) == AgentMessageMarkup.quote(tapback.quote)
                   }) {
                    let key = AgentMessageMarkup.key(tapback.quote)
                    reactions[target.id, default: [:]][key, default: .init()].agent = tapback.tapback
                    if reactions[target.id]?[key]?.isEmpty == true { reactions[target.id]?[key] = nil }
                    if tapback.tapback != nil {
                        deliveries[target.id] = AgentTapbackDelivery(messageID: message.id, timestamp: message.timestamp)
                    } else {
                        deliveries[target.id] = nil
                    }
                    message.blocks[block].text = parts.dropFirst().joined(separator: "\n\n")
                }
            }
            guard message.role == .user,
                  let tapback = AgentMessageMarkup.parseTapback(message.content.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                kept.append(message)
                continue
            }
            let key = AgentMessageMarkup.key(tapback.quote)
            if let target = kept.last(where: { candidate in
                if let id = tapback.ownMessageID { return candidate.role == .user && candidate.id == id }
                return candidate.role == .assistant && agentTextParagraphs(of: candidate).contains { AgentMessageMarkup.key($0) == key }
            }) {
                reactions[target.id, default: [:]][key, default: .init()].user = tapback.tapback
                if reactions[target.id]?[key]?.isEmpty == true { reactions[target.id]?[key] = nil }
            }
        }
        return (kept, reactions, deliveries)
    }
}

/// The text bubbles an agent message shows, in order.
@MainActor func agentTextParagraphs(of message: ChatMessage) -> [String] {
    message.blocks.flatMap { block -> [String] in
        guard block.toolCall == nil, let text = block.text else { return [] }
        return chatTextPieces(AgentMessageMarkup.parseReply(text).text).flatMap { piece -> [String] in
            if case .markdown(let markdown) = piece { return agentMessageParagraphs(markdown) }
            return []
        }
    }
}

// MARK: - Message

/// One message of an agent conversation, drawn as messaging-app bubbles: the
/// user's on the trailing side in blue, the agent's on the leading side in
/// gray. Each paragraph of the agent's reply is its own bubble, so a reply
/// written as a few short texts reads like a few messages.
public struct AgentConversationBubble: View {
    @Environment(\.agentConversationActions) private var actions
    let message: ChatMessage
    let layout: AgentBubbleLayout

    let imagePreview: ((String) -> AnyView)?

    public init(message: ChatMessage, layout: AgentBubbleLayout, imagePreview: ((String) -> AnyView)? = nil) {
        self.message = message
        self.layout = layout
        self.imagePreview = imagePreview
    }

    private var isOutgoing: Bool { message.role == .user }

    private enum Piece: Identifiable {
        case replyQuote(id: String, String)
        case text(id: String, String)
        case completion(id: String, AgentDirective)
        case card(ToolCall)
        case attachment(id: String, AttachmentInfo)

        var id: String {
            switch self {
            case .text(let id, _), .completion(let id, _), .attachment(let id, _): id
            case .card(let tool): tool.id
            case .replyQuote(let id, _): id
            }
        }

        var isBubble: Bool {
            switch self {
            case .text, .attachment: true
            case .completion, .card, .replyQuote: false
            }
        }
    }

    public var body: some View {
        VStack(spacing: AgentBubbleMetrics.runSpacing) {
            if let timestamp = layout.timestamp {
                AgentConversationTimestamp(date: timestamp)
                    .padding(.top, 10)
                    .padding(.bottom, 6)
            }
            let pieces = self.pieces
            let tailIndex = layout.endsRun ? pieces.lastIndex(where: \.isBubble) : nil
            ForEach(Array(pieces.enumerated()), id: \.element.id) { index, piece in
                row(piece, hasTail: index == tailIndex)
            }
            if isOutgoing, let read = message.agentHasRead {
                Text(read ? "Read" : "Delivered", bundle: .module)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.trailing, AgentBubbleMetrics.tailWidth)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .padding(.top, layout.startsRun && layout.timestamp == nil ? AgentBubbleMetrics.senderSpacing : 0)
        .frame(maxWidth: .infinity, alignment: isOutgoing ? .trailing : .leading)
    }

    @ViewBuilder
    private func row(_ piece: Piece, hasTail: Bool) -> some View {
        HStack(spacing: 0) {
            if isOutgoing { Spacer(minLength: AgentBubbleMetrics.oppositeInset) }
            Group {
                switch piece {
                case .replyQuote(_, let quote):
                    AgentReplyQuoteView(quote: quote, isOutgoing: isOutgoing)
                case .text(_, let text):
                    AgentTextBubble(
                        text: text, isOutgoing: isOutgoing, isError: message.isError, hasTail: hasTail,
                        ownMessageID: isOutgoing ? message.id : nil,
                        reactions: layout.reactions[AgentMessageMarkup.key(text)] ?? .init(),
                        // The agent can't react to its own error notices.
                        actions: message.isError ? nil : actions
                    )
                case .attachment(_, let attachment):
                    if attachment.isImage, let imagePreview {
                        imagePreview(attachment.path)
                            .padding(isOutgoing ? .trailing : .leading, AgentBubbleMetrics.tailWidth)
                    } else {
                        AgentAttachmentBubble(attachment: attachment, isOutgoing: isOutgoing, hasTail: hasTail)
                    }
                case .completion(_, let directive):
                    ActivityCompletionRow(directive: directive)
                case .card(let tool):
                    JSONUIToolCard(toolCall: tool, isStreaming: message.isStreaming)
                        .frame(maxWidth: AgentBubbleMetrics.maxWidth, alignment: .leading)
                }
            }
            if !isOutgoing { Spacer(minLength: AgentBubbleMetrics.oppositeInset) }
        }
    }

    private var pieces: [Piece] {
        var result: [Piece] = message.attachmentPaths.enumerated().map { index, attachment in
            .attachment(id: "attachment-\(index)-\(attachment.path)", attachment)
        }
        if isOutgoing {
            let displayed = ChatSession.extractDisplayedContent(from: message.content)
            if message.attachmentPaths.isEmpty {
                for (index, path) in displayed.imagePaths.enumerated() {
                    let name = (path as NSString).lastPathComponent
                    result.append(.attachment(id: "inline-\(index)-\(path)", AttachmentInfo(name: name, path: path, type: "image")))
                }
            }
            let reply = AgentMessageMarkup.parseReply(displayed.text)
            if let quote = reply.quote { result.insert(.replyQuote(id: "user-quote", quote), at: 0) }
            let text = reply.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { result.append(.text(id: "user-text", text)) }
            return result
        }
        if message.isError {
            let text = message.content.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { result.append(.text(id: "error", text)) }
            return result
        }
        for block in message.blocks {
            if let tool = block.toolCall {
                if JSONUITool.matches(tool) { result.append(.card(tool)) }
                continue
            }
            guard let text = block.text else { continue }
            let reply = AgentMessageMarkup.parseReply(text)
            if let quote = reply.quote { result.append(.replyQuote(id: "\(block.id)-quote", quote)) }
            for (pieceIndex, piece) in chatTextPieces(reply.text).enumerated() {
                switch piece {
                case .completion(let directive):
                    result.append(.completion(id: "\(block.id)-completion-\(pieceIndex)", directive))
                case .markdown(let markdown):
                    for (index, paragraph) in agentMessageParagraphs(markdown).enumerated() {
                        result.append(.text(id: "\(block.id)-\(pieceIndex)-\(index)", paragraph))
                    }
                }
            }
        }
        return result
    }
}

/// Splits a reply into the short messages it was written as: paragraphs
/// separated by blank lines. Fenced code blocks stay whole.
nonisolated func agentMessageParagraphs(_ text: String) -> [String] {
    var paragraphs: [String] = []
    var current: [Substring] = []
    var inFence = false

    func flush() {
        let paragraph = current.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if !paragraph.isEmpty { paragraphs.append(paragraph) }
        current = []
    }

    for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
            inFence.toggle()
            current.append(line)
            continue
        }
        if !inFence, trimmed.isEmpty {
            flush()
        } else {
            current.append(line)
        }
    }
    flush()
    return paragraphs
}

// MARK: - Bubbles

nonisolated enum AgentBubbleMetrics {
    #if os(macOS)
    static let maxWidth: CGFloat = 560
    static let oppositeInset: CGFloat = 80
    static let fontSize: CGFloat = 14
    #else
    static let maxWidth: CGFloat = 520
    static let oppositeInset: CGFloat = 48
    static let fontSize: CGFloat = 16
    #endif
    static let cornerRadius: CGFloat = 20
    /// Width the tail occupies beside the bubble body. Bubbles without a tail
    /// reserve it too, so a run of bubbles lines up.
    static let tailWidth: CGFloat = 5
    static let horizontalPadding: CGFloat = 16
    static let verticalPadding: CGFloat = 11
    /// Gap between bubbles from the same sender.
    static let runSpacing: CGFloat = 4
    /// Gap before a bubble when the other sender spoke last.
    static let senderSpacing: CGFloat = 16
}

enum AgentBubblePalette {
    static let outgoing = Color(light: Color.hex(0x0A7CFF), dark: Color.hex(0x0A84FF))
    static let incoming = Color(light: Color.hex(0xE9E9EB), dark: Color.hex(0x2C2C2E))
    static let incomingText = Color(light: .black, dark: .white)
    static let error = Color(light: Color.hex(0xFDE2E1), dark: Color.hex(0x4A1F1D))

    static func markdown(outgoing: Bool) -> MarkdownStyle {
        let text: Color = outgoing ? .white : incomingText
        return MarkdownStyle(
            bodyFontSize: ClaudeTheme.messageSize(AgentBubbleMetrics.fontSize),
            bodyColor: text,
            secondaryColor: text.opacity(0.75),
            accentColor: outgoing ? .white : outgoingLinkColor,
            codeTextColor: text,
            codeBackground: text.opacity(outgoing ? 0.16 : 0.07),
            codeHeaderBackground: text.opacity(0.08),
            borderColor: text.opacity(0.2),
            tableHeaderBackground: text.opacity(0.08),
            lineSpacing: 2,
            blockSpacing: 6,
            cornerRadius: 8
        )
    }

    private static let outgoingLinkColor = Color(light: Color.hex(0x0A7CFF), dark: Color.hex(0x4DA3FF))
}

private struct AgentTextBubble: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if os(iOS)
    @Environment(\.presentTapbackPicker) private var presentPicker
    #endif
    let text: String
    let isOutgoing: Bool
    let isError: Bool
    let hasTail: Bool
    let ownMessageID: UUID?
    var reactions: AgentBubbleReactions
    var actions: AgentConversationActions?

    private var decoratedBubble: some View {
        bubble
            .padding(.top, reactions.isEmpty ? 0 : AgentTapbackBadge.diameter / 2)
            .padding(.trailing, reactions.isEmpty ? 0 : AgentTapbackBadge.diameter / 2)
            .overlay(alignment: .topTrailing) {
                HStack(spacing: -3) {
                    if let agent = reactions.agent {
                        AgentTapbackBadge(tapback: agent, background: AgentBubblePalette.incoming)
                    }
                    if let user = reactions.user {
                        AgentTapbackBadge(tapback: user, background: AgentBubblePalette.outgoing)
                    }
                }
                .fixedSize()
            }
            .animation(reduceMotion ? .easeOut(duration: 0.15) : .spring(duration: 0.32, bounce: 0.25), value: reactions)
    }

    @ViewBuilder private var interactiveBubble: some View {
        #if os(iOS)
        if let actions, actions.react != nil, let presentPicker {
            decoratedBubble
                .contentShape(Rectangle())
                .highPriorityGesture(LongPressGesture(minimumDuration: 0.35).exclusively(before: TapGesture()).onEnded { _ in
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    presentPicker(AgentTapbackSelection(text: text, hasTail: hasTail, ownMessageID: ownMessageID, reactions: reactions, actions: actions))
                })
        } else {
            decoratedBubble.contextMenu { menu }
        }
        #else
        decoratedBubble.contextMenu { menu }
        #endif
    }

    var body: some View {
        interactiveBubble
            .modifier(AgentSwipeToReply(isEnabled: actions != nil) { actions?.reply(text) })
            .frame(maxWidth: AgentBubbleMetrics.maxWidth, alignment: isOutgoing ? .trailing : .leading)
            .accessibilityElement(children: .combine)
            .accessibilityValue(Text(reactions.accessibilityDescription))
            .accessibilityIdentifier(isOutgoing ? "agent-bubble-outgoing" : "agent-bubble-incoming")
            .accessibilityActions {
                if let actions {
                    Button("Reply") { actions.reply(text) }
                    if let react = actions.react {
                        ForEach(AgentTapback.allCases) { tapback in
                            Button(String(localized: tapback.accessibilityName)) { react(tapback == reactions.user ? nil : tapback, text, ownMessageID) }
                        }
                    }
                }
            }
    }

    private var bubble: some View {
        HStack(alignment: .center, spacing: 6) {
            if isError {
                Image(systemName: "exclamationmark.circle.fill")
                    .foregroundStyle(ClaudeTheme.statusError)
            }
            MarkdownContentView(text: text, style: AgentBubblePalette.markdown(outgoing: isOutgoing), expandsHorizontally: false)
        }
        .padding(.vertical, AgentBubbleMetrics.verticalPadding)
        .padding(.leading, AgentBubbleMetrics.horizontalPadding + (isOutgoing ? 0 : AgentBubbleMetrics.tailWidth))
        .padding(.trailing, AgentBubbleMetrics.horizontalPadding + (isOutgoing ? AgentBubbleMetrics.tailWidth : 0))
        .background {
            AgentBubbleShape(isOutgoing: isOutgoing, hasTail: hasTail)
                .fill(isError ? AgentBubblePalette.error : isOutgoing ? AgentBubblePalette.outgoing : AgentBubblePalette.incoming)
        }

    }

    /// Long press (right click on the Mac): tapbacks across the top, like
    /// Messages, then Reply and Copy.
    @ViewBuilder
    private var menu: some View {
        if let react = actions?.react {
            ControlGroup {
                ForEach(AgentTapback.allCases) { tapback in
                    Button {
                        react(tapback == reactions.user ? nil : tapback, text, ownMessageID)
                    } label: {
                        #if os(macOS)
                        Label {
                            Text(tapback.accessibilityName)
                        } icon: {
                            Image(nsImage: tapback.menuImage).renderingMode(.original)
                        }
                        #else
                        Text(tapback.emoji)
                        #endif
                    }
                    .accessibilityLabel(Text(tapback.accessibilityName))
                }
            }
            .controlGroupStyle(.palette)
        }
        if let actions {
            Button("Reply", systemImage: "arrowshape.turn.up.left") { actions.reply(text) }
        }
        Button("Copy", systemImage: "doc.on.doc") { copyToPasteboard(text) }
    }
}

#if os(macOS)
private extension AgentTapback {
    /// A native menu palette uses the button's image for its icon.
    var menuImage: NSImage {
        let glyph = NSAttributedString(string: emoji, attributes: [.font: NSFont.systemFont(ofSize: 18)])
        return NSImage(size: NSSize(width: 24, height: 24), flipped: false) { bounds in
            let size = glyph.size()
            glyph.draw(at: NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2))
            return true
        }
    }
}
#endif

/// The reaction badge pinned to a bubble's top corner.
private struct AgentTapbackBadge: View {
    static let diameter: CGFloat = 30
    let tapback: AgentTapback
    let background: Color

    var body: some View {
        Text(tapback.emoji)
            .font(.system(size: 14))
            .frame(width: Self.diameter, height: Self.diameter)
            .background(Circle().fill(background))
            .overlay(Circle().strokeBorder(ClaudeTheme.background, lineWidth: 2))
            .accessibilityHidden(true)
    }
}

#if os(iOS)
struct AgentTapbackSelection {
    let text: String
    let hasTail: Bool
    let ownMessageID: UUID?
    let reactions: AgentBubbleReactions
    let actions: AgentConversationActions
}

extension EnvironmentValues {
    @Entry var presentTapbackPicker: ((AgentTapbackSelection) -> Void)? = nil
}

struct AgentTapbackPicker: View {
    let selection: AgentTapbackSelection
    let dismiss: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appeared = false

    var body: some View {
        ZStack {
            Rectangle().fill(.regularMaterial)
                .onTapGesture(perform: dismiss)
                .accessibilityHidden(true)
            ViewThatFits(in: .vertical) {
                controls
                ScrollView { controls }
            }
            .padding(12)
        }
        .accessibilityAction(.escape, dismiss)
        .onAppear { appeared = true }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 0) {
                ForEach(Array(AgentTapback.allCases.enumerated()), id: \.element) { index, tapback in
                    Button {
                        dismiss()
                        selection.actions.react?(tapback == selection.reactions.user ? nil : tapback, selection.text, selection.ownMessageID)
                    } label: {
                        Text(tapback.emoji)
                            .font(.system(size: 25))
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background {
                                if tapback == selection.reactions.user {
                                    Circle().fill(AgentBubblePalette.outgoing)
                                }
                            }
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel(Text(tapback.accessibilityName))
                    .accessibilityAddTraits(tapback == selection.reactions.user ? .isSelected : [])
                    .scaleEffect(appeared || reduceMotion ? 1 : 0.45)
                    .animation(reduceMotion ? nil : .spring(duration: 0.32, bounce: 0.28).delay(Double(index) * 0.025), value: appeared)
                }
            }
            .buttonStyle(.plain)
            .padding(5)
            .glassEffect(.regular, in: Capsule())
            .frame(maxWidth: 352)

            AgentTextBubble(text: selection.text, isOutgoing: selection.ownMessageID != nil, isError: false, hasTail: selection.hasTail,
                            ownMessageID: selection.ownMessageID, reactions: selection.reactions, actions: nil)
                .allowsHitTesting(false)

            VStack(alignment: .leading, spacing: 0) {
                Button {
                    dismiss()
                    selection.actions.reply(selection.text)
                } label: {
                    Label("Reply", systemImage: "arrowshape.turn.up.left")
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                }
                Divider()
                Button {
                    dismiss()
                    copyToPasteboard(selection.text)
                } label: {
                    Label("Copy", systemImage: "doc.on.doc")
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                }
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 16)
            .frame(maxWidth: 220)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20))
        }
        .frame(maxWidth: AgentBubbleMetrics.maxWidth, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }
}
#endif

/// The message a user's reply quotes, shown above their bubble.
private struct AgentReplyQuoteView: View {
    let quote: String
    let isOutgoing: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "arrowshape.turn.up.left.fill")
                .font(.system(size: ClaudeTheme.messageSize(10)))
            Text(quote)
                .font(.system(size: ClaudeTheme.messageSize(AgentBubbleMetrics.fontSize - 2)))
                .lineLimit(2)
        }
        .foregroundStyle(ClaudeTheme.textSecondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(ClaudeTheme.textTertiary.opacity(0.5), lineWidth: 1)
        )
        .padding(isOutgoing ? .trailing : .leading, AgentBubbleMetrics.tailWidth)
        .frame(maxWidth: AgentBubbleMetrics.maxWidth * 0.85, alignment: isOutgoing ? .trailing : .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text("Reply to \(quote)"))
    }
}

/// Drag a bubble toward the trailing side to reply to it, like Messages.
/// Touch only: on the Mac a drag selects text, so Reply lives in the menu.
private struct AgentSwipeToReply: ViewModifier {
    let isEnabled: Bool
    let onReply: () -> Void
    @State private var offset: CGFloat = 0
    @State private var armed = false

    private static let threshold: CGFloat = 56
    private static let maxOffset: CGFloat = 80

    func body(content: Content) -> some View {
        #if os(iOS)
        if isEnabled {
            content
                .offset(x: offset)
                .background(alignment: .leading) {
                    Image(systemName: "arrowshape.turn.up.left.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(armed ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                        .scaleEffect(armed ? 1.15 : 0.8)
                        .opacity(Double(min(1, offset / Self.threshold)))
                        .offset(x: offset - 30)
                        .accessibilityHidden(true)
                }
                .simultaneousGesture(
                    DragGesture(minimumDistance: 16)
                        .onChanged { value in
                            // Leave vertical scrolling to the list.
                            guard value.translation.width > 0,
                                  abs(value.translation.width) > abs(value.translation.height) * 1.6 else {
                                if offset != 0 { settle() }
                                return
                            }
                            let width = value.translation.width
                            offset = width <= Self.threshold ? width : Self.threshold + (width - Self.threshold) * 0.3
                            offset = min(offset, Self.maxOffset)
                            let nowArmed = offset >= Self.threshold
                            if nowArmed != armed {
                                armed = nowArmed
                                if nowArmed { UIImpactFeedbackGenerator(style: .medium).impactOccurred() }
                            }
                        }
                        .onEnded { _ in
                            if armed { onReply() }
                            settle()
                        }
                )
        } else {
            content
        }
        #else
        content
        #endif
    }

    private func settle() {
        armed = false
        withAnimation(.spring(duration: 0.3, bounce: 0.3)) { offset = 0 }
    }
}

private struct AgentAttachmentBubble: View {
    let attachment: AttachmentInfo
    let isOutgoing: Bool
    let hasTail: Bool

    var body: some View {
        if attachment.isImage, let image = loadedImage {
            image
                .resizable()
                .scaledToFill()
                .frame(maxWidth: 240, maxHeight: 240)
                .clipShape(RoundedRectangle(cornerRadius: AgentBubbleMetrics.cornerRadius, style: .continuous))
                .padding(isOutgoing ? .trailing : .leading, AgentBubbleMetrics.tailWidth)
                .accessibilityLabel(attachment.name)
        } else {
            Label(attachment.name, systemImage: attachment.isImage ? "photo" : "doc")
                .font(.system(size: ClaudeTheme.messageSize(AgentBubbleMetrics.fontSize - 1)))
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(isOutgoing ? Color.white : AgentBubblePalette.incomingText)
                .padding(.vertical, AgentBubbleMetrics.verticalPadding)
                .padding(.leading, AgentBubbleMetrics.horizontalPadding + (isOutgoing ? 0 : AgentBubbleMetrics.tailWidth))
                .padding(.trailing, AgentBubbleMetrics.horizontalPadding + (isOutgoing ? AgentBubbleMetrics.tailWidth : 0))
                .background {
                    AgentBubbleShape(isOutgoing: isOutgoing, hasTail: hasTail)
                        .fill(isOutgoing ? AgentBubblePalette.outgoing : AgentBubblePalette.incoming)
                }
                .frame(maxWidth: AgentBubbleMetrics.maxWidth, alignment: isOutgoing ? .trailing : .leading)
        }
    }

    /// Only files on this device load; the phone shows a desktop path as a chip.
    private var loadedImage: Image? {
        #if os(macOS)
        NSImage(contentsOfFile: attachment.path).map(Image.init(nsImage:))
        #else
        UIImage(contentsOfFile: attachment.path).map(Image.init(uiImage:))
        #endif
    }
}

/// The agent is working on a reply: three pulsing dots in a gray bubble.
public struct AgentTypingBubble: View {
    public init() {}

    public var body: some View {
        HStack(spacing: 0) {
            TimelineView(.animation(minimumInterval: 1.0 / 30)) { context in
                let time = context.date.timeIntervalSinceReferenceDate
                HStack(spacing: 4) {
                    ForEach(0..<3, id: \.self) { index in
                        let phase = (sin((time * 2 * .pi / 1.2) - Double(index) * 0.7) + 1) / 2
                        Circle()
                            .fill(AgentBubblePalette.incomingText.opacity(0.3 + 0.4 * phase))
                            .frame(width: 8, height: 8)
                            .offset(y: -2 * phase)
                    }
                }
            }
            .padding(.vertical, 15)
            .padding(.leading, 18 + AgentBubbleMetrics.tailWidth)
            .padding(.trailing, 18)
            .background { AgentBubbleShape(isOutgoing: false, hasTail: true).fill(AgentBubblePalette.incoming) }
            Spacer(minLength: 0)
        }
        .padding(.top, AgentBubbleMetrics.senderSpacing)
        .accessibilityElement()
        .accessibilityLabel(Text("Typing…"))
        .accessibilityIdentifier("agent-typing-indicator")
    }
}

private struct AgentConversationTimestamp: View {
    let date: Date

    var body: some View {
        Text(Self.label(for: date))
            .font(.system(size: ClaudeTheme.messageSize(11), weight: .medium))
            .foregroundStyle(ClaudeTheme.textTertiary)
            .frame(maxWidth: .infinity)
    }

    /// "Today 3:41 PM", "Yesterday 9:02 AM", "Monday 9:02 AM", or a full date.
    static func label(for date: Date, now: Date = .now, calendar: Calendar = .current) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        if calendar.isDateInToday(date) { return String(localized: "Today \(time)") }
        if calendar.isDateInYesterday(date) { return String(localized: "Yesterday \(time)") }
        if let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day,
           days < 7, days > 0 {
            return "\(date.formatted(.dateTime.weekday(.wide))) \(time)"
        }
        return date.formatted(date: .abbreviated, time: .shortened)
    }
}

// MARK: - Shape

/// A rounded bubble with an optional messaging-app tail at the bottom corner
/// on the sender's side. The body always leaves `tailWidth` free on that side.
nonisolated struct AgentBubbleShape: InsettableShape {
    var isOutgoing: Bool
    var hasTail: Bool
    var inset: CGFloat = 0

    func inset(by amount: CGFloat) -> AgentBubbleShape {
        var copy = self
        copy.inset += amount
        return copy
    }

    func path(in rect: CGRect) -> Path {
        let rect = rect.insetBy(dx: inset, dy: inset)
        // Drawn for the trailing (outgoing) side, then mirrored for incoming.
        let path = trailingPath(width: rect.width, height: rect.height)
        var transform = CGAffineTransform(translationX: rect.minX, y: rect.minY)
        if !isOutgoing {
            transform = transform.translatedBy(x: rect.width, y: 0).scaledBy(x: -1, y: 1)
        }
        return path.applying(transform)
    }

    private func trailingPath(width: CGFloat, height: CGFloat) -> Path {
        let tail = AgentBubbleMetrics.tailWidth
        let body = max(0, width - tail)
        let radius = min(AgentBubbleMetrics.cornerRadius, height / 2, body / 2)
        guard hasTail, height >= 24 else {
            return Path(roundedRect: CGRect(x: 0, y: 0, width: body, height: height), cornerRadius: radius, style: .continuous)
        }
        var p = Path()
        p.move(to: CGPoint(x: radius, y: 0))
        p.addLine(to: CGPoint(x: body - radius, y: 0))
        p.addQuadCurve(to: CGPoint(x: body, y: radius), control: CGPoint(x: body, y: 0))
        // Down the trailing edge to where the tail starts curving out.
        p.addLine(to: CGPoint(x: body, y: max(radius, height - 10)))
        p.addCurve(
            to: CGPoint(x: width, y: height),
            control1: CGPoint(x: body, y: height - 3),
            control2: CGPoint(x: width - 1, y: height)
        )
        // Back under the tail into the bottom edge.
        p.addCurve(
            to: CGPoint(x: body - 7, y: height - 3),
            control1: CGPoint(x: width - 4, y: height + 0.5),
            control2: CGPoint(x: body - 3, y: height - 1)
        )
        p.addCurve(
            to: CGPoint(x: body - radius - 4, y: height),
            control1: CGPoint(x: body - 11, y: height),
            control2: CGPoint(x: body - radius, y: height)
        )
        p.addLine(to: CGPoint(x: radius, y: height))
        p.addQuadCurve(to: CGPoint(x: 0, y: height - radius), control: CGPoint(x: 0, y: height))
        p.addLine(to: CGPoint(x: 0, y: radius))
        p.addQuadCurve(to: CGPoint(x: radius, y: 0), control: CGPoint(x: 0, y: 0))
        p.closeSubpath()
        return p
    }
}

// MARK: - Helpers

@MainActor
private func copyToPasteboard(_ text: String) {
    #if os(macOS)
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
    #else
    UIPasteboard.general.string = text
    #endif
}

#Preview("Agent conversation") {
    let start = Date().addingTimeInterval(-600)
    let messages = [
        ChatMessage(role: .user, content: "Can you check if the nightly build passed?", timestamp: start),
        ChatMessage(role: .assistant, content: "On it.\n\nIt passed — all 212 tests green.\n\nWant me to ship it to TestFlight?", timestamp: start.addingTimeInterval(20)),
        ChatMessage(role: .user, content: "Yes please", timestamp: start.addingTimeInterval(40)),
        ChatMessage(role: .assistant, content: "Ok", timestamp: start.addingTimeInterval(45)),
    ]
    ScrollView {
        VStack(spacing: 2) {
            ForEach(ChatTranscriptListItem.items(for: messages, agentConversation: true)) { item in
                ChatTranscriptMessageRow(item: item)
            }
            AgentTypingBubble()
        }
        .padding()
    }
    .frame(width: 420, height: 520)
}
