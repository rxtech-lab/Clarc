import Foundation
import RxCodeCore

/// Per-window observable bridge between chat views (RxCodeChatKit) and the app-layer services.
///
/// The app target creates one `ChatBridge` per window, sets up action handlers, and keeps the
/// streaming state properties updated. Chat views consume this object via the SwiftUI environment.
@Observable
@MainActor
public final class ChatBridge {

    // MARK: - Streaming State (pushed by AppState)

    public var messages: [ChatMessage] = []
    /// The active thread's checkout, used to resolve relative edit paths in chat.
    public var workingDirectory: String?
    public var isStreaming: Bool = false
    public var interruptedSessionID: String?
    public var isThinking: Bool = false
    /// True while persisted messages are being loaded from disk for the current session.
    /// MessageListView uses this to keep the ScrollView hidden until messages are present,
    /// preventing the empty → populated "blink" when switching to a session not in memory.
    public var isLoadingFromDisk: Bool = false
    public var streamingStartDate: Date?
    /// Running output-token count for the in-flight turn. Resets on each new stream and
    /// updates as the CLI emits cumulative usage. Surfaced beside the streaming indicator.
    public var liveOutputTokens: Int = 0
    public var lastTurnContextUsedPercentage: Double?
    public var agentProvider: AgentProvider = .claudeCode
    /// Raw model identifier for the active session/window (e.g. `<clientId>::<model>` for ACP).
    public var selectedModelID: String = ""
    /// Whether the current session's agent can take input into a turn that is
    /// already running. Drives the "steer now" action on queued messages; when
    /// false the queue's only options are to wait for the turn to end or to
    /// interrupt it.
    public var canSteer: Bool = false
    public var queueDispatchInProgress = false
    public var modelDisplayName: String = ""
    /// The studio the selected local model opens in. Anything but `.chat`
    /// replaces the message list with that studio, and the message becomes
    /// the prompt of one generation (or decision).
    public var studioKind: LocalStudioKind = .chat
    /// The selected local studio model's id; nil for chat models.
    public var studioModelID: String?
    public var videoModelDownloadedAt: Date?
    public var videoRequiresStartImage = false
    @ObservationIgnored public var resolveVideoRules: ((VideoGenerationSettings, StudioModelConfig?) async throws -> VideoModelRules?)?
    @ObservationIgnored public var readVideoCheckpointFrameRate: (() async -> Int?)?
    /// The selected model generates video instead of chatting.
    public var isVideoModel: Bool { studioKind == .video }
    /// Shared with the menu bar and every chat window. The active chat selects the provider.
    public var accountRateLimits: AccountRateLimits?
    /// Standalone ChatKit hosts can supply just a fetch handler.
    @ObservationIgnored private lazy var standaloneRateLimits = AccountRateLimits()
    public var rateLimitUsage: RateLimitUsage? {
        (accountRateLimits ?? standaloneRateLimits)[agentProvider]?.usage
    }
    /// Usage-limit advice for the selected provider and model, e.g. "only ~2
    /// more tasks fit in the 5-hour limit"; nil when limits need no attention.
    public var rateLimitAdvice: RateLimitAdvice?
    /// True when the active ACP session/selection is Google Antigravity.
    public var isGoogleAntigravity: Bool = false
    /// True when Google Antigravity is available to select from the provider menu.
    public var hasGoogleAntigravity: Bool = false
    /// True when the selected ACP client supports provider account usage limits (e.g. Antigravity, OpenCode).
    public var supportsACPUsage: Bool = false
    /// Usage from the integration linked to this window's selected ACP client.
    public var acpUsageSnapshot: UsagePluginSnapshot?
    public var sessionStats: ChatSessionStats = ChatSessionStats()
    public var autoPreviewSettings: AttachmentAutoPreviewSettings = AttachmentAutoPreviewSettings()
    public var appVersion: String = ""
    public var claudeVersion: String?
    public var codexVersion: String?
    /// Changes when the local composer begins a new send. Message containers
    /// use this to clear any active-turn scroll state before AppState appends
    /// the next user row, matching the mobile send flow.
    public var sendRequestID: UUID?

    /// User decision summaries for `ExitPlanMode` tool calls in the current session,
    /// keyed by `toolCallId`. Pushed by AppState from per-session state and persisted
    /// SwiftData rows. Read by `PlanCardView` and `pendingPlans` so the chip surfaces
    /// the user's decision even after the CLI's own follow-up tool_result has replaced
    /// `ToolCall.result` (which happens on every reload of a CLI-backed session).
    public var planDecisionSummaries: [String: String] = [:]

    // MARK: - Action Handlers (set up by the app target)

    public var computerUseDecisionHandler: ((PermissionRequest, PermissionDecision) async -> Void)?
    public var mcpMentionNamesHandler: ((String?) async -> [String])?
    public var projectMentionCandidatesHandler: (() -> [ProjectMentionCandidate])?
    public var sendHandler: (() async -> Void)?
    /// Attaches transcript text the user selected to a composer. `nil` hides
    /// the selection actions.
    public var askAboutSelectionHandler: ((String, ChatSelectionDestination) -> Void)?
    /// Whether selection actions offer "Ask in Side Chat".
    public var supportsSideChat = false
    public var cancelStreamingHandler: (() async -> Void)?
    public var resumeInterruptedTurnHandler: ((String) async -> Void)?
    public var sendSlashCommandHandler: ((String) async -> Void)?
    public var runTerminalCommandHandler: ((String) async -> Void)?
    public var editAndResendHandler: ((UUID, String) async -> Void)?
    public var deleteGenerationHandler: ((String, UUID) async throws -> Void)?
    /// Asks the studio's setup agent to build a settings form from the model's
    /// README. Takes the model id and the form being replaced, if any.
    public var generateStudioConfigHandler: ((String, StudioModelConfig?) async throws -> StudioModelConfig)?
    public var fetchLocalModelFooterHandler: (() async -> (modelID: String, cached: Int, preparing: Bool, canRelease: Bool))?
    public var releaseLocalModelHandler: ((String) async -> Bool)?
    public var fetchLocalResourcesHandler: (() async -> (memory: UInt64?, gpu: UInt64?, context: Int?))?
    public var fetchRateLimitHandler: ((AgentProvider) async -> RateLimitUsage?)?
    public var refreshACPUsageHandler: ((Bool) async -> Void)?
    public var setSessionProviderHandler: ((AgentProvider) -> Void)?
    public var selectGoogleAntigravityHandler: (() -> Void)?
    public var togglePlanModeHandler: (() async -> Void)?
    public var enqueueMessageHandler: ((String, [Attachment]) -> Void)?
    public var removeQueuedMessageHandler: ((UUID) -> Void)?
    public var dequeueNextForFlushHandler: (() -> QueuedMessage?)?
    public var sendQueuedNowHandler: ((UUID) async -> Void)?
    public var sendAllQueuedAsOneHandler: (() async -> Void)?
    public var steerQueuedMessageHandler: ((UUID) async -> Bool)?
    public var steerAllQueuedAsOneHandler: (() async -> Bool)?

    // MARK: - Init

    public init() {}

    // MARK: - Action Methods

    public func send() async {
        await sendHandler?()
    }

    public func markUserSendRequested() {
        sendRequestID = UUID()
    }

    public func cancelStreaming() async {
        await cancelStreamingHandler?()
    }

    public func sendSlashCommand(_ command: String) async {
        await sendSlashCommandHandler?(command)
    }

    public func runTerminalCommand(_ command: String) async {
        await runTerminalCommandHandler?(command)
    }

    public func editAndResend(messageId: UUID, newContent: String) async {
        await editAndResendHandler?(messageId, newContent)
    }

    public func fetchRateLimit() async -> RateLimitUsage? {
        let provider = agentProvider
        guard let fetchRateLimitHandler else { return rateLimitUsage }
        if let accountRateLimits {
            return await fetchRateLimitHandler(provider) ?? accountRateLimits[provider]?.usage
        }
        let usage = await standaloneRateLimits.refresh(for: provider) { await fetchRateLimitHandler(provider) }
        return usage ?? standaloneRateLimits[provider]?.usage
    }

    public func refreshACPUsage(force: Bool = false) async {
        await refreshACPUsageHandler?(force)
    }

    public func setSessionProvider(_ provider: AgentProvider) {
        setSessionProviderHandler?(provider)
    }

    public func selectGoogleAntigravity() {
        selectGoogleAntigravityHandler?()
    }

    public func togglePlanMode() async {
        await togglePlanModeHandler?()
    }

    public func enqueueMessage(text: String, attachments: [Attachment]) {
        enqueueMessageHandler?(text, attachments)
    }

    public func removeQueuedMessage(id: UUID) {
        removeQueuedMessageHandler?(id)
    }

    public func dequeueNextForFlush() -> QueuedMessage? {
        dequeueNextForFlushHandler?()
    }

    public func sendQueuedNow(id: UUID) async {
        await sendQueuedNowHandler?(id)
    }

    public func sendAllQueuedAsOne() async {
        await sendAllQueuedAsOneHandler?()
    }

    /// Hand a queued message to the turn that is already running, leaving it
    /// running. Returns `false` when the turn wouldn't take it — the message
    /// stays queued and still goes out when the turn ends.
    @discardableResult
    public func steerQueuedMessage(id: UUID) async -> Bool {
        await steerQueuedMessageHandler?(id) ?? false
    }

    @discardableResult
    public func steerAllQueuedAsOne() async -> Bool {
        await steerAllQueuedAsOneHandler?() ?? false
    }

    // MARK: - Plan Decision State

    /// True when the most recent `ExitPlanMode` tool call in the chat is awaiting
    /// a user decision. Drives the input-bar lock so the user cannot send a stray
    /// message while the plan card is still showing Accept/Reject buttons.
    ///
    /// Only the most recent ExitPlanMode matters — older pending cards are
    /// either superseded by a newer decision or no longer the active state.
    public var hasPendingPlanDecision: Bool {
        for messageIdx in messages.indices.reversed() {
            let message = messages[messageIdx]
            for blockIdx in message.blocks.indices.reversed() {
                guard let toolCall = message.blocks[blockIdx].toolCall,
                      PlanLogic.isExitPlanMode(toolCall) else { continue }

                if planDecisionSummaries[toolCall.id] != nil { return false }
                if PlanLogic.isPlanDecided(toolCall) { return false }

                // If anything came after this ExitPlanMode — later blocks in the
                // same message, or any later message — the chat continued past
                // it, so the user must have already acted on the plan. Covers
                // edge cases where neither the persisted decision nor the
                // in-memory result has caught up yet (e.g. mid-reconcile).
                let hasLaterBlock = blockIdx < message.blocks.count - 1
                let hasLaterMessage = messageIdx < messages.count - 1
                if hasLaterBlock || hasLaterMessage { return false }

                return true
            }
        }
        return false
    }

    /// All `ExitPlanMode` tool calls in the current session, mapped to a
    /// presentation-ready `PendingPlan`. Includes both undecided plans (banner
    /// surfaces these) and decided plans (inline chip renders the outcome).
    /// Superseded plans are excluded so a re-emitted plan replaces the prior one.
    public var pendingPlans: [PendingPlan] {
        var collected: [PendingPlan] = []
        for message in messages {
            for block in message.blocks {
                guard let toolCall = block.toolCall,
                      PlanLogic.isExitPlanMode(toolCall) else { continue }
                if PlanLogic.isSupersededExitPlanMode(
                    toolCall: toolCall,
                    in: message,
                    allMessages: messages
                ) { continue }

                let inlineMd = toolCall.input["plan"]?.stringValue ?? ""
                let markdown: String = inlineMd.isEmpty
                    ? (PlanLogic.fallbackPlanMarkdown(in: message)
                        ?? PlanLogic.latestPriorPlanMarkdown(before: message, in: messages)
                        ?? "")
                    : inlineMd

                let persistedSummary = planDecisionSummaries[toolCall.id]
                let decided = persistedSummary != nil || PlanLogic.isPlanDecided(toolCall)
                let summary: String? = persistedSummary
                    ?? (PlanLogic.isPlanDecided(toolCall) ? toolCall.result : nil)
                let isStreaming = message.isStreaming && markdown.isEmpty
                collected.append(PendingPlan(
                    toolCallId: toolCall.id,
                    markdown: markdown,
                    isStreaming: isStreaming,
                    isDecided: decided,
                    decisionSummary: summary
                ))
            }
        }
        return collected
    }
}
