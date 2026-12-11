import Foundation
import RxCodeCore

struct ChatMessageGroup: Identifiable {
    let id: UUID
    let messages: [ChatMessage]
    let isTransientGroup: Bool
}

func chatPartitionByStreaming(_ messages: [ChatMessage]) -> (settled: [ChatMessage], streaming: [ChatMessage]) {
    var settled: [ChatMessage] = []
    var streaming: [ChatMessage] = []
    for message in messages {
        if message.isStreaming {
            streaming.append(message)
        } else {
            settled.append(message)
        }
    }
    return (settled, streaming)
}

func chatStreamingBoundaryIndex(in messages: [ChatMessage]) -> Int {
    var index = messages.count - 1
    while index >= 0 && messages[index].role == .assistant && !messages[index].isError {
        index -= 1
    }
    return index + 1
}

func chatSuppressPlanReadyFollowups(in messages: [ChatMessage]) -> [ChatMessage] {
    var result: [ChatMessage] = []
    var assistantRun: [ChatMessage] = []

    func flushAssistantRun() {
        guard !assistantRun.isEmpty else { return }
        let hasExitPlan = assistantRun.contains { PlanLogic.containsExitPlanMode($0) }
        var hasRecentPlanCard = false

        for message in assistantRun {
            if hasExitPlan && PlanLogic.isPurePlanFileWriteMessage(message) {
                continue
            }

            _ = hasRecentPlanCard

            if PlanLogic.containsExitPlanMode(message) {
                hasRecentPlanCard = true
            }
            result.append(message)
        }

        assistantRun.removeAll(keepingCapacity: true)
    }

    for message in messages {
        if message.role == .user {
            flushAssistantRun()
            result.append(message)
            continue
        }

        assistantRun.append(message)
    }
    flushAssistantRun()

    return result
}

func chatMessageGroups(_ messages: [ChatMessage], minGroupSize: Int = 2) -> [ChatMessageGroup] {
    var result: [ChatMessageGroup] = []
    var accumulator: [ChatMessage] = []

    func flushAccumulator() {
        guard !accumulator.isEmpty else { return }
        let toolCount = accumulator.reduce(0) { $0 + $1.blocks.compactMap(\.toolCall).count }
        // A completion headline names the run, so even a single tool call forms a group.
        let isCompleted = accumulator.contains(where: chatIsActivityCompletion)
        if toolCount >= minGroupSize || (isCompleted && toolCount > 0) {
            result.append(ChatMessageGroup(id: accumulator[0].id, messages: accumulator, isTransientGroup: true))
        } else {
            for message in accumulator {
                result.append(ChatMessageGroup(id: message.id, messages: [message], isTransientGroup: false))
            }
        }
        accumulator = []
    }

    for message in messages.flatMap(chatSplitToolRuns) {
        if chatIsPureTransientMessage(message) {
            accumulator.append(message)
        } else if chatIsActivityCompletion(message) {
            // The agent's completion message closes the run of tool calls before it.
            accumulator.append(message)
            flushAccumulator()
        } else if chatIsInvisibleMessage(message) {
            continue
        } else {
            flushAccumulator()
            result.append(ChatMessageGroup(id: message.id, messages: [message], isTransientGroup: false))
        }
    }
    flushAccumulator()

    return result
}

/// Splits an assistant message that mixes narration with groupable tool calls
/// (e.g. "I'll check the file…" + Bash) into segments, so its tool calls can join
/// the adjacent tool-only messages instead of forming a separate group. Each
/// activity completion directive becomes its own segment so it can close the tool
/// run before it. The first segment keeps the message id; later segments get
/// stable ids derived from it.
func chatSplitToolRuns(_ message: ChatMessage) -> [ChatMessage] {
    guard message.role == .assistant, !message.isError, !message.isCompactBoundary,
          message.attachmentPaths.isEmpty
    else { return [message] }

    let pieces = message.blocks.flatMap(chatSegmentPieces)
    guard pieces.contains(where: { $0.kind != .content }),
          message.blocks.contains(where: { !chatIsGroupableBlock($0) })
    else { return [message] }

    var runs: [(kind: ChatSegmentKind, blocks: [MessageBlock])] = []
    for piece in pieces {
        // Each completion closes its own tool run, so completions never merge.
        if piece.kind != .completion, piece.kind == runs.last?.kind {
            runs[runs.count - 1].blocks.append(piece.block)
        } else {
            runs.append((piece.kind, [piece.block]))
        }
    }

    // The duration footer belongs on a visible bubble, not inside a collapsed tool group.
    let footerIndex = runs.lastIndex { $0.kind == .content } ?? runs.count - 1
    return runs.enumerated().map { index, run in
        ChatMessage(
            id: index == 0 ? message.id : chatSegmentID(message.id, index: index),
            role: message.role,
            blocks: run.blocks,
            isStreaming: message.isStreaming,
            isResponseComplete: message.isResponseComplete,
            timestamp: message.timestamp,
            duration: index == footerIndex ? message.duration : nil
        )
    }
}

/// Markdown and activity completion directives in a text block, in order.
enum ChatTextPiece: Equatable {
    case markdown(String)
    case completion(AgentDirective)
}

/// Splits assistant text so activity completions render as status rows rather than raw
/// directive syntax. Text without completions comes back as a single Markdown piece.
func chatTextPieces(_ text: String) -> [ChatTextPiece] {
    let segments = AgentDirective.segments(in: text)
    // Most text has no directives; return it without rebuilding the string.
    if segments.count == 1, case .text(let only) = segments[0] { return [.markdown(only)] }

    var pieces: [ChatTextPiece] = []
    var markdown = ""
    for segment in segments {
        switch segment {
        case .text(let part):
            markdown += part
        case .directive(let directive) where directive.isActivityCompletion:
            if !markdown.isEmpty { pieces.append(.markdown(markdown)) }
            markdown = ""
            pieces.append(.completion(directive))
        case .directive(let directive):
            markdown += directive.source
        }
    }
    if !markdown.isEmpty { pieces.append(.markdown(markdown)) }
    // The line breaks around a completion are not content of their own.
    guard pieces.contains(where: { if case .completion = $0 { true } else { false } }) else { return pieces }
    return pieces.filter {
        guard case .markdown(let markdown) = $0 else { return true }
        return !chatIsBlank(markdown)
    }
}

/// Whitespace-only text renders nothing. Stops at the first visible character.
private func chatIsBlank(_ text: String) -> Bool {
    text.allSatisfy(\.isWhitespace)
}

/// The directive that closed a tool group, when the agent named the activity's outcome.
func chatActivityCompletion(in messages: [ChatMessage]) -> AgentDirective? {
    var completion: AgentDirective?
    for text in messages.flatMap(\.blocks).compactMap(\.text) {
        for case .completion(let directive) in chatTextPieces(text) {
            completion = directive
        }
    }
    return completion
}

extension AgentDirective {
    /// The headline shown for a finished activity, even when the agent left it empty.
    var displayTitle: String {
        title ?? String(localized: "Finished computer use", bundle: .module)
    }
}

private enum ChatSegmentKind {
    /// Narration and cards shown in a bubble.
    case content
    /// Tool calls collapsed into a group.
    case tools
    /// A directive that closes the tool group before it.
    case completion
}

/// The pieces of one block, keyed by how they group. Blank text is dropped: local
/// models can emit it before each tool call, and a separate streaming bubble for it
/// would split adjacent tools.
private func chatSegmentPieces(of block: MessageBlock) -> [(kind: ChatSegmentKind, block: MessageBlock)] {
    if let tool = block.toolCall {
        return [(chatCanGroupTool(tool) ? .tools : .content, block)]
    }
    guard let text = block.text else { return [(.content, block)] }
    var pieces: [(kind: ChatSegmentKind, block: MessageBlock)] = []
    for piece in chatTextPieces(text) {
        let id = pieces.isEmpty ? block.id : "\(block.id)-\(pieces.count)"
        switch piece {
        case .markdown(let markdown):
            guard !chatIsBlank(markdown) else { continue }
            pieces.append((.content, .text(markdown, id: id)))
        case .completion(let directive):
            pieces.append((.completion, .text(directive.source, id: id)))
        }
    }
    return pieces
}

private func chatIsGroupableBlock(_ block: MessageBlock) -> Bool {
    block.toolCall.map(chatCanGroupTool) ?? false
}

private func chatSegmentID(_ id: UUID, index: Int) -> UUID {
    var bytes = id.uuid
    bytes.15 ^= UInt8(truncatingIfNeeded: index)
    bytes.14 ^= 0xA5
    return UUID(uuid: bytes)
}

private enum ChatTextKind {
    case blank, completion, visible
}

private func chatTextKind(_ text: String) -> ChatTextKind {
    var kind = ChatTextKind.blank
    for piece in chatTextPieces(text) {
        switch piece {
        case .markdown(let markdown):
            if !chatIsBlank(markdown) { return .visible }
        case .completion:
            kind = .completion
        }
    }
    return kind
}

private func chatIsPureTransientMessage(_ message: ChatMessage) -> Bool {
    guard message.role == .assistant, !message.isError, !message.isCompactBoundary,
          message.agentPhoto == nil, message.attachmentPaths.isEmpty, message.blocks.allSatisfy({ $0.isText || $0.toolCall != nil })
    else { return false }
    let hasVisibleText = message.blocks.contains {
        guard let text = $0.text else { return false }
        return chatTextKind(text) != .blank
    }
    if hasVisibleText { return false }

    let toolCalls = message.blocks.compactMap(\.toolCall)
    guard !toolCalls.isEmpty else { return false }

    let hasNonTransient = toolCalls.contains { !chatCanGroupTool($0) }
    return !hasNonTransient
}

/// A message that only says the agent finished its browser or computer-use activity.
private func chatIsActivityCompletion(_ message: ChatMessage) -> Bool {
    guard message.role == .assistant, !message.isError, !message.isCompactBoundary,
          message.agentPhoto == nil, message.attachmentPaths.isEmpty, message.blocks.allSatisfy({ $0.toolCall == nil })
    else { return false }
    let kinds = message.blocks.map { chatTextKind($0.text ?? "") }
    return kinds.contains(.completion) && !kinds.contains(.visible)
}

private func chatIsInvisibleMessage(_ message: ChatMessage) -> Bool {
    guard message.role == .assistant, !message.isError, !message.isCompactBoundary, !message.isStreaming,
          message.agentPhoto == nil, message.attachmentPaths.isEmpty else { return false }
    // Whitespace-only text (e.g. a "\n\n" emitted between tool calls) renders nothing,
    // so it must not split a run of tool calls into separate groups.
    return message.blocks.allSatisfy {
        $0.toolCall == nil && chatTextKind($0.text ?? "") == .blank
    }
}

/// Presentation policy independent of provider-specific tool names and permission categories.
func chatCanGroupTool(_ tool: ToolCall) -> Bool {
    !["askuserquestion", "imagegeneration"].contains(tool.name.lowercased())
        && !PlanLogic.isExitPlanMode(tool)
        && !PlanLogic.isPlanFileWrite(tool)
        && tool.name != ReviewCountdownCard.toolName
        && !JSONUITool.matches(tool)
}
