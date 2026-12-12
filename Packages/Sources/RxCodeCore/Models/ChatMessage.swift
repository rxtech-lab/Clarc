import Foundation

// MARK: - Message Block

public struct MessageBlock: Identifiable, Codable, Sendable, Equatable {
    public let id: String
    public var text: String?
    public var toolCall: ToolCall?

    public var isText: Bool { text != nil }
    public var isToolCall: Bool { toolCall != nil }

    public static func text(_ text: String, id: String = UUID().uuidString) -> MessageBlock {
        MessageBlock(id: id, text: text, toolCall: nil)
    }

    public static func toolCall(_ toolCall: ToolCall) -> MessageBlock {
        MessageBlock(id: toolCall.id, text: nil, toolCall: toolCall)
    }
}

/// Identifies one visible bubble, or the entire message when it renders as one row.
public nonisolated struct AgentMessageDeletion: Codable, Hashable, Sendable {
    public let messageID: UUID
    public let bubbleID: String?

    public init(messageID: UUID, bubbleID: String? = nil) {
        self.messageID = messageID
        self.bubbleID = bubbleID
    }

    public var key: String { bubbleID ?? "" }
}

// MARK: - Chat Message

public struct ChatMessage: Identifiable, Codable, Sendable, Equatable {
    public let id: UUID
    public let role: Role
    public var blocks: [MessageBlock]
    public var isStreaming: Bool
    public var isResponseComplete: Bool
    public let timestamp: Date
    public var attachmentPaths: [AttachmentInfo]
    public var agentPhoto: AgentPhotoReference?
    public var duration: TimeInterval?
    public var isError: Bool

    /// Set for outgoing agent conversation messages with delivery tracking.
    public var agentHasRead: Bool?
    public var agentReadAt: Date?
    /// Display deletions retain provider history and stable pagination anchors.
    public var deletedAgentBubbles: Set<String>?

    public func hidesAgentBubble(_ id: String = "") -> Bool {
        deletedAgentBubbles?.contains("") == true || deletedAgentBubbles?.contains(id) == true
    }

    public mutating func mergeAgentBubbleDeletions(_ other: Set<String>?) {
        guard let other, !other.isEmpty else { return }
        deletedAgentBubbles = (deletedAgentBubbles ?? []).union(other)
    }

    public mutating func markAgentRead(at date: Date = .now) {
        guard agentHasRead == false else { return }
        agentHasRead = true
        agentReadAt = date
    }

    public var isCompactBoundary: Bool
    /// Projects explicitly referenced by `@` mention in this message.
    public var referencedProjectIDs: [UUID]?

    public init(
        id: UUID = UUID(),
        role: Role,
        content: String = "",
        blocks: [MessageBlock]? = nil,
        isStreaming: Bool = false,
        isResponseComplete: Bool = false,
        timestamp: Date = Date(),
        attachments: [Attachment] = [],
        duration: TimeInterval? = nil,
        isError: Bool = false,
        isCompactBoundary: Bool = false,
        referencedProjectIDs: [UUID]? = nil,
        agentPhoto: AgentPhotoReference? = nil
    ) {
        self.id = id
        self.role = role
        if let blocks {
            self.blocks = blocks
        } else if !content.isEmpty {
            self.blocks = [.text(content)]
        } else {
            self.blocks = []
        }
        self.isStreaming = isStreaming
        self.isResponseComplete = isResponseComplete
        self.timestamp = timestamp
        self.attachmentPaths = attachments.map {
            AttachmentInfo(name: $0.name, path: $0.path, type: $0.type.rawValue)
        }
        self.agentPhoto = agentPhoto
        self.duration = duration
        self.isError = isError
        self.isCompactBoundary = isCompactBoundary
        self.referencedProjectIDs = referencedProjectIDs?.isEmpty == false ? referencedProjectIDs : nil
    }

    // MARK: - Codable

    private enum CodingKeys: String, CodingKey {
        case id, role, blocks, isStreaming, isResponseComplete, timestamp, attachmentPaths, duration, isError, isCompactBoundary
        case agentHasRead, agentReadAt, referencedProjectIDs, agentPhoto, deletedAgentBubbles
        case content, toolCalls
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        deletedAgentBubbles = try container.decodeIfPresent(Set<String>.self, forKey: .deletedAgentBubbles)
        agentHasRead = try container.decodeIfPresent(Bool.self, forKey: .agentHasRead)
        agentReadAt = try container.decodeIfPresent(Date.self, forKey: .agentReadAt)
        referencedProjectIDs = try container.decodeIfPresent([UUID].self, forKey: .referencedProjectIDs)
        id = try container.decode(UUID.self, forKey: .id)
        role = try container.decode(Role.self, forKey: .role)
        isStreaming = try container.decodeIfPresent(Bool.self, forKey: .isStreaming) ?? false
        isResponseComplete = try container.decodeIfPresent(Bool.self, forKey: .isResponseComplete) ?? false
        timestamp = try container.decode(Date.self, forKey: .timestamp)
        attachmentPaths = try container.decodeIfPresent([AttachmentInfo].self, forKey: .attachmentPaths) ?? []
        agentPhoto = try container.decodeIfPresent(AgentPhotoReference.self, forKey: .agentPhoto)
        duration = try container.decodeIfPresent(TimeInterval.self, forKey: .duration)
        isError = try container.decodeIfPresent(Bool.self, forKey: .isError) ?? false
        isCompactBoundary = try container.decodeIfPresent(Bool.self, forKey: .isCompactBoundary) ?? false

        if let decodedBlocks = try container.decodeIfPresent([MessageBlock].self, forKey: .blocks) {
            blocks = decodedBlocks
        } else {
            var migrated: [MessageBlock] = []
            if let content = try container.decodeIfPresent(String.self, forKey: .content),
               !content.isEmpty {
                migrated.append(.text(content))
            }
            if let toolCalls = try container.decodeIfPresent([ToolCall].self, forKey: .toolCalls) {
                for tc in toolCalls {
                    migrated.append(.toolCall(tc))
                }
            }
            blocks = migrated
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(deletedAgentBubbles, forKey: .deletedAgentBubbles)
        try container.encodeIfPresent(agentHasRead, forKey: .agentHasRead)
        try container.encodeIfPresent(agentReadAt, forKey: .agentReadAt)
        try container.encodeIfPresent(referencedProjectIDs, forKey: .referencedProjectIDs)
        try container.encode(id, forKey: .id)
        try container.encode(role, forKey: .role)
        try container.encode(blocks, forKey: .blocks)
        try container.encode(isStreaming, forKey: .isStreaming)
        try container.encode(isResponseComplete, forKey: .isResponseComplete)
        try container.encode(timestamp, forKey: .timestamp)
        try container.encode(attachmentPaths, forKey: .attachmentPaths)
        try container.encodeIfPresent(agentPhoto, forKey: .agentPhoto)
        try container.encodeIfPresent(duration, forKey: .duration)
        if isError { try container.encode(isError, forKey: .isError) }
        if isCompactBoundary { try container.encode(isCompactBoundary, forKey: .isCompactBoundary) }
    }

    // MARK: - Convenience Accessors

    public var content: String {
        get {
            blocks.compactMap(\.text).joined(separator: "\n\n")
        }
        set {
            blocks.removeAll { $0.isText }
            if !newValue.isEmpty {
                blocks.insert(.text(newValue), at: 0)
            }
        }
    }

    public var toolCalls: [ToolCall] {
        blocks.compactMap(\.toolCall)
    }

    public mutating func appendText(_ text: String) {
        if let lastTextIndex = blocks.lastIndex(where: { $0.isText }) {
            blocks[lastTextIndex].text! += text
        } else {
            blocks.append(.text(text))
        }
    }

    public mutating func appendToolCall(_ toolCall: ToolCall) {
        blocks.append(.toolCall(toolCall))
    }

    public func toolCallIndex(id: String) -> Int? {
        blocks.firstIndex(where: { $0.toolCall?.id == id })
    }

    public mutating func setToolResult(id: String, result: String, isError: Bool) {
        guard let index = toolCallIndex(id: id),
              let toolCall = blocks[index].toolCall else { return }
        if result.isEmpty && !isError && !toolCall.keepsEmptyResult {
            blocks.remove(at: index)
        } else {
            blocks[index].toolCall?.result = result
            blocks[index].toolCall?.isError = isError
        }
    }

    public mutating func finalizeToolCalls(dropIncomplete: Bool = true) {
        blocks.removeAll { block in
            guard let toolCall = block.toolCall else { return false }
            if toolCall.result == nil {
                return dropIncomplete && !toolCall.isKeepAlways
            }
            if toolCall.keepsEmptyResult { return false }
            return toolCall.result?.isEmpty == true && !toolCall.isError
        }
    }

    /// Cancel-time finalizer for a paused assistant turn.
    ///
    /// Unlike `finalizeToolCalls()`, tool calls still awaiting a result are
    /// kept rather than dropped, so pausing a stream leaves the in-progress
    /// work visible instead of making the whole bubble disappear:
    /// - Keep-always tools (Edit, Write, Agent, …) keep a `nil` result so the
    ///   UI renders them with its built-in "Interrupted" badge.
    /// - Other tools (Bash, Read, Grep, MCP, …) — which the chat list hides
    ///   unless they carry a result — are given an explicit interrupted
    ///   result so they still render.
    /// Completed tools with an empty result are still discarded, matching
    /// `finalizeToolCalls()` so a paused turn looks consistent with a finished one.
    public mutating func markStreamInterrupted() {
        isStreaming = false
        for index in blocks.indices {
            guard let toolCall = blocks[index].toolCall,
                  toolCall.result == nil,
                  !toolCall.isKeepAlways else { continue }
            blocks[index].toolCall?.result = "Interrupted"
            blocks[index].toolCall?.isError = true
        }
        blocks.removeAll { block in
            guard let toolCall = block.toolCall, toolCall.result != nil else { return false }
            if toolCall.keepsEmptyResult { return false }
            return toolCall.result?.isEmpty == true && !toolCall.isError
        }
    }
}

// MARK: - Attachment Info

public struct AttachmentInfo: Codable, Sendable, Equatable {
    public let name: String
    public let path: String
    public let type: String
    /// The encrypted copy a paired phone downloads, for files an agent sent.
    public var transfer: AgentFileTransfer?
    /// Pixel size of an image, upright, when the sender measured it. Lets a
    /// conversation reserve the photo's frame before the photo loads.
    public var width: Int?
    public var height: Int?

    public var isImage: Bool { type == "image" }

    /// Whether the image is wider than tall, or `nil` when it wasn't measured.
    public var imageOrientation: ImageOrientation? {
        guard let width, let height, width > 0, height > 0 else { return nil }
        return ImageOrientation(width: width, height: height)
    }

    public init(name: String, path: String, type: String, transfer: AgentFileTransfer? = nil,
                width: Int? = nil, height: Int? = nil) {
        self.name = name
        self.path = path
        self.type = type
        self.transfer = transfer
        self.width = width
        self.height = height
    }
}

// MARK: - Role

public enum Role: String, Codable, Sendable {
    case user
    case assistant
}

// MARK: - Tool Call

public struct ToolCall: Identifiable, Codable, Sendable, Equatable {
    public let id: String
    public let name: String
    public var input: [String: JSONValue]
    public var result: String?
    public var isError: Bool

    /// Identifier used to look up a display label, including the server for external MCP tools.
    public var actionNameIdentifier: String {
        let wrapper = name.lowercased()
        let bridgeServer = wrapper.hasPrefix("mcp__") ? String(wrapper.dropFirst(5)) : ""
        guard wrapper == "mcptoolcall" || ToolActionName.ideServers.contains(bridgeServer) else { return name }
        let fields = [input["tool"], input["toolName"], input["tool_name"], input["name"],
                      input["params"]?["name"], input["function"]?["name"]]
        for field in fields {
            guard let raw = (field?.stringValue ?? field?["name"]?.stringValue)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                !raw.isEmpty, raw.lowercased() != "mcptoolcall" else { continue }
            if raw.hasPrefix("mcp__") { return raw }
            let server = [input["server"], input["serverName"], input["server_name"]]
                .compactMap { $0?.stringValue ?? $0?["name"]?.stringValue }
                .first { !$0.isEmpty } ?? bridgeServer
            if !server.isEmpty { return "mcp__\(server)__\(raw)" }
            return raw.hasPrefix("ide__") ? raw : "mcp__\(raw)"
        }
        return name
    }

    /// Short identifier retained for callers that need the original IDE operation.
    public var displayedToolName: String {
        let identifier = actionNameIdentifier
        if let operation = ToolActionName.ideOperation(for: identifier),
           identifier.contains("ide__") {
            return "ide__\(operation)"
        }
        return identifier
    }

    /// The name of a single new to-do is useful in activity rows when the call supplies it.
    public var namedTodoActionLabel: String? {
        guard let operation = ToolActionName.ideOperation(for: actionNameIdentifier),
              ["add_todo", "add_todos", "todos"].contains(operation) else { return nil }
        let arguments = input["arguments"]?.objectValue ?? input["params"]?["arguments"]?.objectValue ?? input
        for field in ["title", "content", "name"] {
            // An MCP wrapper can use its top-level "name" as the tool identifier.
            if field == "name", arguments == input, actionNameIdentifier != name { continue }
            guard let title = arguments[field]?.stringValue?.split(whereSeparator: \.isNewline)
                .first?.trimmingCharacters(in: .whitespaces), !title.isEmpty else { continue }
            return "Adding " + (title.count > 80 ? String(title.prefix(79)) + "…" : title)
        }
        return nil
    }

    public var isImageGeneration: Bool {
        let lower = name.lowercased()
        return lower == "imagegeneration" || ((lower == "ide__generate_media" || lower.hasSuffix("__ide__generate_media"))
            && input["kind"]?.stringValue == "image")
    }

    public var hasNonEmptyResult: Bool {
        result.map { !$0.isEmpty } ?? false
    }

    /// Tool name for the synthetic card shown when a failing before-session-stop
    /// hook auto-continues the agent. Rendered specially by `ToolResultView`.
    public static let autoContinueToolName = "Auto-continue"

    /// Tool names that must stay in the message block even without a result —
    /// either because the result would be empty by design, or because the UI
    /// needs to render them before the user/CLI produces a result.
    public static let keepAlwaysNames: Set<String> = [
        "agent", "edit", "multiedit", "multi_edit", "write", "askuserquestion", "exitplanmode", "exit_plan_mode",
        // The review countdown card renders its live timer (and Stop / Start-now
        // buttons) while `result == nil`; without this the render filter would
        // drop the whole card until the countdown finished and a result landed.
        ReviewCountdownCard.toolName.lowercased(),
        // The video card shows its progress before the clip exists.
        VideoGenerationProgress.toolName.lowercased(),
    ]

    public var isKeepAlways: Bool {
        Self.keepAlwaysNames.contains(name.lowercased())
    }

    /// Completed read/execution tools may have an empty result, but the chat UI
    /// still needs the block so it can count them in the collapsed tool summary
    /// or render detected shell file changes.
    public var keepsEmptyResult: Bool {
        let category = ToolCategory(toolName: name)
        return isKeepAlways
            || category.isTransient
            || category == .mcp
            || isShellExecutionTool
            || !detectedShellFileChanges.isEmpty
    }

    public init(
        id: String,
        name: String,
        input: [String: JSONValue] = [:],
        result: String? = nil,
        isError: Bool = false
    ) {
        self.id = id
        self.name = name
        self.input = input
        self.result = result
        self.isError = isError
    }
}

// MARK: - File Edit Extraction

public extension ToolCall {
    struct FileChangeDiff: Sendable, Equatable {
        public let path: String
        public let diff: String

        public init(path: String, diff: String) {
            self.path = path
            self.diff = diff
        }

        /// The changed lines flattened in the format used by older thread records.
        public var hunk: PreviewFile.EditHunk {
            guard let lines = changedLines else {
                return PreviewFile.EditHunk(oldString: "", newString: diff)
            }
            return PreviewFile.EditHunk(
                oldString: lines.removed.joined(separator: "\n"),
                newString: lines.added.joined(separator: "\n")
            )
        }

        /// Keep each patch hunk's context and position so it can be reverse-applied.
        public var anchoredHunks: [PreviewFile.EditHunk] {
            var hunks: [PreviewFile.EditHunk] = []
            var old = ""
            var new = ""
            var offset: Int?

            func appendHunk() {
                guard let offset, old != new else { return }
                hunks.append(PreviewFile.EditHunk(oldString: old, newString: new, newLineOffset: offset))
            }

            for line in diff.components(separatedBy: "\n") {
                if line.hasPrefix("@@ ") {
                    appendHunk()
                    old = ""
                    new = ""
                    let range = line.split(separator: " ").dropFirst(2).first
                    let bounds = range?.dropFirst().split(separator: ",") ?? []
                    if range?.first == "+", let first = bounds.first, let start = Int(first), start >= 0 {
                        // A zero-length range starts after the preceding line.
                        offset = bounds.count == 2 && bounds.last == "0" ? start : max(0, start - 1)
                    } else {
                        offset = nil
                    }
                } else if offset != nil, let marker = line.first {
                    if marker == " " || marker == "-" { old += line.dropFirst() + "\n" }
                    if marker == " " || marker == "+" { new += line.dropFirst() + "\n" }
                }
            }
            appendHunk()
            return hunks.isEmpty ? [hunk] : hunks
        }

        /// Counts patch rows directly so blank changed lines are included.
        public var lineCounts: (added: Int, removed: Int) {
            if let lines = changedLines {
                return (lines.added.count, lines.removed.count)
            }
            return (PreviewFile.EditHunk.lineCount(diff), 0)
        }

        private var changedLines: (added: [String], removed: [String])? {
            let rawLines = diff.components(separatedBy: "\n")
            // Some agents (notably Codex on new-file creation) emit `diff` as
            // the file's plain content with no `+`/`-`/`@@` markers. Treat
            // that as an all-additions hunk so sidebar counts and the diff
            // renderer don't collapse to empty.
            let hasAnyMarker = rawLines.contains {
                $0.hasPrefix("+") || $0.hasPrefix("-") || $0.hasPrefix("@@")
            }
            guard hasAnyMarker else { return nil }
            var removed: [String] = []
            var added: [String] = []
            var isInHunk = false
            for rawLine in rawLines {
                if rawLine.hasPrefix("@@") {
                    isInHunk = true
                    continue
                }
                if !isInHunk, rawLine.hasPrefix("---") || rawLine.hasPrefix("+++") { continue }
                if rawLine.hasPrefix("-") {
                    removed.append(String(rawLine.dropFirst()))
                } else if rawLine.hasPrefix("+") {
                    added.append(String(rawLine.dropFirst()))
                }
            }
            return (added, removed)
        }
    }

    /// Edit/MultiEdit/Write input → list of (old, new) hunks. Returns `[]` for
    /// non-edit tools or malformed input. Write is represented as a single
    /// hunk with `oldString == ""` and `newString == content`, so the existing
    /// diff renderer treats a Write as a pure-additions diff.
    var fileEditHunks: [PreviewFile.EditHunk] {
        switch name.lowercased() {
        case "edit":
            guard let old = input["old_string"]?.stringValue,
                  let new = input["new_string"]?.stringValue else { return [] }
            return [PreviewFile.EditHunk(oldString: old, newString: new)]
        case "multiedit", "multi_edit":
            guard let edits = input["edits"]?.arrayValue else { return [] }
            return edits.compactMap { entry in
                guard let obj = entry.objectValue,
                      let old = obj["old_string"]?.stringValue,
                      let new = obj["new_string"]?.stringValue else { return nil }
                return PreviewFile.EditHunk(oldString: old, newString: new)
            }
        case "write":
            guard let content = input["content"]?.stringValue else { return [] }
            return [PreviewFile.EditHunk(oldString: "", newString: content)]
        default:
            return []
        }
    }

    var fileChangeDiffs: [FileChangeDiff] {
        guard name.lowercased() == "edit",
              let changes = input["changes"]?.arrayValue else { return [] }

        return changes.compactMap { entry in
            guard let obj = entry.objectValue,
                  let path = obj["path"]?.stringValue,
                  let diff = obj["diff"]?.stringValue,
                  !diff.isEmpty else { return nil }
            return FileChangeDiff(path: path, diff: diff)
        }
    }

    var editedFilePath: String? {
        guard ["edit", "multiedit", "multi_edit", "write"].contains(name.lowercased()) else { return nil }
        return input["file_path"]?.stringValue ?? fileChangeDiffs.first?.path
    }
}

// MARK: - File Edit Summary

public struct FileEditSummary: Identifiable, Sendable {
    public let id = UUID()
    public let path: String
    public let name: String
    public let hunks: [PreviewFile.EditHunk]
    /// True if any contributing tool was Write — old content was overwritten,
    /// not surgically edited.
    public let containsWrite: Bool
    /// File contents captured at the moment this thread first touched the path.
    /// Fixed once set — never overwritten by subsequent edits in the same thread.
    /// Acts as the "before" side of the snapshot-pair diff.
    public let originalContent: String?
    /// File contents re-read from disk after each successful edit tool_result
    /// in this thread. Overwritten on every subsequent edit so the "after"
    /// side always reflects this thread's most recent committed state,
    /// independent of any concurrent edits from other threads/agents.
    public let modifiedContent: String?
    /// True when another thread or external tool modified the file between two
    /// edits in this thread — diff rendering prefers anchored `hunks` so the
    /// other thread's lines are rendered as context rather than attributed here.
    public let hasExternalInterleaving: Bool
    /// True when the most recent edit in this thread deleted the file on disk.
    public let isDeleted: Bool
    /// True when two concurrent mutating shell spans overlapped without a
    /// decisive PID/token tie-breaker.
    public let isAmbiguous: Bool

    public init(
        path: String,
        name: String,
        hunks: [PreviewFile.EditHunk],
        containsWrite: Bool,
        originalContent: String? = nil,
        modifiedContent: String? = nil,
        hasExternalInterleaving: Bool = false,
        isDeleted: Bool = false,
        isAmbiguous: Bool = false
    ) {
        self.path = path
        self.name = name
        self.hunks = hunks
        self.containsWrite = containsWrite
        self.originalContent = originalContent
        self.modifiedContent = modifiedContent
        self.hasExternalInterleaving = hasExternalInterleaving
        self.isDeleted = isDeleted
        self.isAmbiguous = isAmbiguous
    }
}
