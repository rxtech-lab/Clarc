import Foundation

// MARK: - Stream Event (Top-Level)

public enum StreamEvent: Sendable {
    case system(SystemEvent)
    case assistant(AssistantMessage)
    case user(UserMessage)
    case result(ResultEvent)
    case rateLimitEvent(RateLimitInfo)
    case todoSnapshot(TodoSnapshotEvent)
    case computerUseWindows([ComputerUseMonitorWindow])
    case acpModelsDiscovered(ACPModelsDiscoveredEvent)
    case acpThinkingLevelsDiscovered(clientId: String, model: String, levels: [ReasoningLevel])
    case acpSteeringAvailable(Bool)
    case acpSteeredMessage(ChatMessage, confirmed: Bool)
    case acpModeStateChanged(ACPModeStateEvent)
    case acpRestoreFailed(ACPRestoreFailureEvent)

    // MARK: Incremental blocks

    /// A chunk of assistant text. The legacy CLI backends deliver the same
    /// information inside `.unknown` as a raw `content_block_delta` frame,
    /// which forces every non-Claude backend to synthesize Claude wire JSON
    /// just to be understood. Backends built on RxAgentSDK emit this instead.
    case textDelta(String)
    /// The model is reasoning. Carries the reasoning text where the backend
    /// exposes it; the UI currently only uses the fact that it arrived.
    case thinkingDelta(String)
    /// A tool call has begun but its arguments have not finished streaming.
    case toolCallStarted(id: String, name: String)
    /// The tool call's complete, parsed arguments — emitted exactly once.
    case toolCallInput(id: String, input: [String: JSONValue])

    /// A wire frame the backend did not decode. Only the legacy CLI backends
    /// produce this; `AppState.handlePartialEvent(_:for:)` parses it.
    case unknown(String)
}

// MARK: - ACP Mode State

/// Live-confirmed permission-mode state reported by an ACP session.
public struct ACPModeStateEvent: Sendable, Equatable {
    public let clientId: String
    public let availableModes: [PermissionMode]
    public let confirmedMode: PermissionMode?
    public let hasNativeAuto: Bool
    public let nativeAutoName: String?
    public let isAntigravity: Bool
    public let modeSwitchFailed: Bool
    public let failureMessage: String?
    public let holdNextPromptForManualConfirmation: Bool

    public init(
        clientId: String,
        availableModes: [PermissionMode],
        confirmedMode: PermissionMode?,
        hasNativeAuto: Bool,
        nativeAutoName: String? = nil,
        isAntigravity: Bool = false,
        modeSwitchFailed: Bool = false,
        failureMessage: String? = nil,
        holdNextPromptForManualConfirmation: Bool = false
    ) {
        self.clientId = clientId
        self.availableModes = availableModes
        self.confirmedMode = confirmedMode
        self.hasNativeAuto = hasNativeAuto
        self.nativeAutoName = nativeAutoName
        self.isAntigravity = isAntigravity
        self.modeSwitchFailed = modeSwitchFailed
        self.failureMessage = failureMessage
        self.holdNextPromptForManualConfirmation = holdNextPromptForManualConfirmation
    }
}

// MARK: - ACP Session Restore Failure

/// Emitted when resuming/loading a persisted ACP session fails so the UI can
/// keep the saved transcript and unsent prompt and offer Retry / Start fresh.
public struct ACPRestoreFailureEvent: Sendable, Equatable {
    public let sessionId: String
    public let clientId: String
    public let message: String

    public init(sessionId: String, clientId: String, message: String) {
        self.sessionId = sessionId
        self.clientId = clientId
        self.message = message
    }
}

// MARK: - ACP Models Discovered

/// Emitted after `session/new` succeeds when the agent advertises a model
/// selector. AppState writes the discovered list back to the matching
/// `ACPClientSpec` so the picker stays in sync with the agent.
public struct ACPModelsDiscoveredEvent: Sendable {
    public let clientId: String
    public let config: ACPModelConfig

    public init(clientId: String, config: ACPModelConfig) {
        self.clientId = clientId
        self.config = config
    }
}

// MARK: - System Event

public struct SystemEvent: Sendable {
    public let subtype: String
    public let sessionId: String?
    public let tools: [String]?
    public let model: String?
    public let claudeCodeVersion: String?
    /// Background-task id for `task_started` / `task_updated` / `task_notification`
    /// system events. Recent Claude Code runs long tasks (background shells,
    /// subagents) as "backend agents" that outlive the turn that spawned them.
    public let taskId: String?
    /// Normalized status for a background-task event: the top-level `status`
    /// (task_notification) or `patch.status` (task_updated). Nil for
    /// `task_started` (which has no status and means "running").
    public let taskStatus: String?

    public init(subtype: String, sessionId: String?, tools: [String]?, model: String?,
                claudeCodeVersion: String?, taskId: String? = nil, taskStatus: String? = nil) {
        self.subtype = subtype
        self.sessionId = sessionId
        self.tools = tools
        self.model = model
        self.claudeCodeVersion = claudeCodeVersion
        self.taskId = taskId
        self.taskStatus = taskStatus
    }
}

// MARK: - Assistant Message

public struct AssistantMessage: Sendable {
    public let id: String?
    public let role: String
    public let content: [ContentBlock]
    public let usage: UsageInfo?

    public init(id: String? = nil, role: String, content: [ContentBlock], usage: UsageInfo? = nil) {
        self.id = id
        self.role = role
        self.content = content
        self.usage = usage
    }
}

// MARK: - Content Block

public enum ContentBlock: Sendable {
    case text(String)
    case toolUse(id: String, name: String, input: [String: JSONValue])
    case thinking(String)
}

// MARK: - User Message (Tool Result)

public struct UserMessage: Sendable {
    public let toolUseId: String?
    public let content: String
    public let isError: Bool
    /// Claude Code's `--replay-user-messages` echo of a stdin user frame,
    /// emitted when the CLI takes that input into a turn.
    public let isReplay: Bool

    public init(toolUseId: String?, content: String, isError: Bool, isReplay: Bool = false) {
        self.toolUseId = toolUseId
        self.content = content
        self.isError = isError
        self.isReplay = isReplay
    }
}

// MARK: - Todo Snapshot Event

public struct TodoSnapshotEvent: Sendable {
    public let sessionId: String?
    public let items: [TodoItem]

    public init(sessionId: String?, items: [TodoItem]) {
        self.sessionId = sessionId
        self.items = items
    }
}

// MARK: - Usage Info

public struct UsageInfo: Sendable {
    public let inputTokens: Int
    public let outputTokens: Int
    public let cacheCreationInputTokens: Int
    public let cacheReadInputTokens: Int

    public init(inputTokens: Int, outputTokens: Int, cacheCreationInputTokens: Int, cacheReadInputTokens: Int) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheCreationInputTokens = cacheCreationInputTokens
        self.cacheReadInputTokens = cacheReadInputTokens
    }
}

// MARK: - Context Window Info

public struct ContextWindowInfo: Sendable {
    public let usedPercentage: Double
    public let remainingPercentage: Double

    public init(usedPercentage: Double, remainingPercentage: Double) {
        self.usedPercentage = usedPercentage
        self.remainingPercentage = remainingPercentage
    }
}

// MARK: - Result Event

public struct ResultEvent: Sendable {
    public let durationMs: Double?
    public let totalCostUsd: Double?
    public let sessionId: String
    public let isError: Bool
    public let totalTurns: Int?
    public let usage: UsageInfo?
    public let contextWindow: ContextWindowInfo?
    /// `origin.kind` from the CLI's `result` message. Recent Claude Code emits
    /// autonomous follow-up results for background/"backend agent" work tagged
    /// `origin.kind == "task-notification"`. A user-driven turn's own result has
    /// no origin (or a non-task-notification kind). See `isTaskNotification`.
    public let originKind: String?

    /// True when this result is an autonomous background follow-up rather than
    /// the end of the user's turn. Such results must NOT tear down the turn
    /// (keep streaming, keep the process alive). Mirrors `claude-agent-acp`'s
    /// `message.origin?.kind === "task-notification"` gate.
    public var isTaskNotification: Bool { originKind == "task-notification" }

    public init(durationMs: Double?, totalCostUsd: Double?, sessionId: String, isError: Bool,
                totalTurns: Int?, usage: UsageInfo?, contextWindow: ContextWindowInfo?,
                originKind: String? = nil) {
        self.durationMs = durationMs
        self.totalCostUsd = totalCostUsd
        self.sessionId = sessionId
        self.isError = isError
        self.totalTurns = totalTurns
        self.usage = usage
        self.contextWindow = contextWindow
        self.originKind = originKind
    }
}

// MARK: - Rate Limit Info

public struct RateLimitInfo: Sendable {
    public let status: String
    public let retrySec: Double?

    public init(status: String, retrySec: Double?) {
        self.status = status
        self.retrySec = retrySec
    }
}
