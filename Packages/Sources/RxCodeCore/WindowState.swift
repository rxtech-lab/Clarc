import Foundation
import SwiftUI

// MARK: - AppStorageKeys

/// Raw UserDefaults keys used for persisted UI state.
public enum AppStorageKeys {
    /// Persisted visibility of the right inspector sidebar.
    public static let showRightSidebar = "showRightSidebar"
    /// Last visible width of the right inspector sidebar.
    public static let rightInspectorWidth = "rightInspectorWidth"
    public static let rightInspectorLayout = "rightInspectorLayout"
}

// MARK: - RightInspectorPanelLayout

public enum RightInspectorPanelLayout {
    public static let minimumWidth: Double = 420
    public static let defaultWidth: Double = 520
    public static let maximumWidth: Double = 1_200
    public static let minimumMainContentWidth: Double = 480

    public static func maximumWidth(in containerWidth: CGFloat, minimumMainWidth: CGFloat = minimumMainContentWidth) -> CGFloat {
        guard containerWidth.isFinite, containerWidth > 0 else {
            return CGFloat(maximumWidth)
        }
        let availableWidth = Double(containerWidth - minimumMainWidth)
        return CGFloat(max(minimumWidth, min(maximumWidth, availableWidth)))
    }

    public static func restoredWidth(from storedWidth: Double, maxAllowedWidth: CGFloat? = nil) -> CGFloat {
        guard storedWidth.isFinite, storedWidth >= minimumWidth else {
            return clamp(defaultWidth, maxAllowedWidth: maxAllowedWidth)
        }
        return clamp(storedWidth, maxAllowedWidth: maxAllowedWidth)
    }

    public static func persistedWidth(from measuredWidth: CGFloat, isVisible: Bool) -> Double? {
        guard isVisible, measuredWidth.isFinite, measuredWidth >= CGFloat(minimumWidth) else {
            return nil
        }
        return Double(measuredWidth)
    }

    public static func resizedWidth(
        startWidth: Double,
        leadingEdgeTranslation: CGFloat,
        maxAllowedWidth: CGFloat
    ) -> Double {
        let proposedWidth = startWidth - Double(leadingEdgeTranslation)
        return Double(clamp(proposedWidth, maxAllowedWidth: maxAllowedWidth))
    }

    private static func clamp(_ width: Double, maxAllowedWidth: CGFloat?) -> CGFloat {
        let upperBound = max(
            minimumWidth,
            min(maximumWidth, Double(maxAllowedWidth ?? CGFloat(maximumWidth)))
        )
        return CGFloat(max(minimumWidth, min(width, upperBound)))
    }
}

// MARK: - InspectorTab

public enum InspectorTab: String, CaseIterable, Codable, Sendable {
    case terminal = "Terminal"
    case run = "Run"
    case views = "Views"
    case extensions = "Extensions"

    public static var availableCases: [Self] {
        allCases.filter { $0 != .extensions || ExtensionFeatures.isV2Enabled }
    }

    public var title: LocalizedStringResource {
        switch self {
        case .terminal: "Terminal"
        case .run: "Run"
        case .views: "Views"
        case .extensions: "Extensions"
        }
    }

    public var titleText: String {
        String(localized: title)
    }

    public var icon: String {
        switch self {
        case .terminal: "apple.terminal"
        case .run: "play.fill"
        case .views: "square.grid.2x2"
        case .extensions: "puzzlepiece.extension"
        }
    }
}

// MARK: - ChatSelectionRequest

/// Text selected in a chat transcript, to attach to a composer.
public struct ChatSelectionRequest: Equatable, Sendable {
    public let id = UUID()
    public let text: String

    public init(text: String) {
        self.text = text
    }
}

// MARK: - InspectorMode

public enum InspectorMode: String, CaseIterable, Codable, Identifiable, Sendable {
    // Preserve the former Review destination's persisted pane identity.
    case changes = "Review"
    case inspector = "Inspector"
    case preview = "Preview"
    case browser = "Browser"

    public var id: Self { self }

    public var title: LocalizedStringResource {
        switch self {
        case .changes: "Changes"
        case .inspector: "Tools"
        case .preview: "Preview"
        case .browser: "Browser"
        }
    }

    public var titleText: String {
        String(localized: title)
    }
}

// MARK: - QueuedMessage

public struct QueuedMessage: Identifiable, Sendable {
    public let id: UUID
    public var text: String
    public var attachments: [Attachment]
    public let voiceProvider: AgentProvider?
    /// The agent jobs this message reports. Set (possibly empty) only on
    /// messages RxCode queued for an agent; `nil` for anything a person wrote.
    public let reportedJobIDs: [UUID]?
    /// The job that assigned this message to the thread. Its `id` is then the
    /// delivery's id, and it always runs as a turn of its own.
    public let assignmentJobID: UUID?
    public let referencedProjectIDs: [UUID]

    public var requiresSeparateTurn: Bool { assignmentJobID != nil || reportedJobIDs != nil }

    public init(
        id: UUID = UUID(), text: String, attachments: [Attachment], voiceProvider: AgentProvider? = nil,
        reportedJobIDs: [UUID]? = nil, assignmentJobID: UUID? = nil, referencedProjectIDs: [UUID] = []
    ) {
        self.assignmentJobID = assignmentJobID
        self.id = id
        self.text = text
        self.attachments = attachments
        self.voiceProvider = voiceProvider
        self.reportedJobIDs = reportedJobIDs
        self.referencedProjectIDs = referencedProjectIDs
    }
}

/// Per-window independent UI/session state. Does not own services or shared data.
/// A full-pane destination in the sidebar's "General" section. Ordered as the
/// sidebar renders it, so `allCases` drives nothing but stays meaningful.
public enum GeneralRoute: String, Codable, Sendable, CaseIterable, Hashable {
    case tasks
    case briefing
    /// Personal agents, their subagents, memory and schedules.
    case agents
    /// Kept so saved windows and links still decode. Schedules now live in the
    /// Agents tab, which this route opens.
    case scheduled

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let value = try container.decode(String.self)
        if value == "chat" {
            self = .agents
        } else if let route = Self(rawValue: value) {
            self = route
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unknown workspace route: \(value)")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var displayName: LocalizedStringResource {
        switch self {
        case .tasks: return "Projects"
        case .briefing: return "Briefing"
        case .agents: return "Agents"
        case .scheduled: return "Scheduled"
        }
    }

    public var displayNameText: String {
        String(localized: displayName)
    }

    public var systemImage: String {
        switch self {
        case .tasks: return "checklist"
        case .briefing: return "text.page"
        case .agents: return "person.2.badge.gearshape"
        case .scheduled: return "calendar.badge.clock"
        }
    }

    /// Routes whose page hosts a chat, so a pending thread load must survive
    /// navigating to them.
    public var hostsChat: Bool { self == .agents }
}

public enum ConversationRequest: Equatable, Sendable {
    case workspaceHistory
    case newWorkspaceChat(localModelID: String? = nil)
    case thread(id: String, projectID: UUID? = nil, inAgents: Bool = false)
}

public enum ConversationOpening: Equatable, Sendable {
    case loading(id: String, projectID: UUID?, inAgents: Bool, inBenchmark: Bool = false)
    case unavailable
    case benchmarkMemberUnavailable

    public var isWithinBenchmark: Bool {
        switch self {
        case .loading(_, _, _, let inBenchmark): inBenchmark
        case .unavailable: false
        case .benchmarkMemberUnavailable: true
        }
    }
}

@Observable
@MainActor
public final class WindowState {

    // MARK: - Window Identity

    public let id = UUID()

    public var mcpAppLoader: MCPAppLoader?
    public var newSessionKey: String { "__new_\(id.uuidString)__" }

    // MARK: - Project / Session Selection

    public var selectedProject: Project?
    public var currentSessionId: String?
    public var agentHubEntryRequested = false
    public var showsWorkspaceConversation = false
    public var conversationOpening: ConversationOpening?
    public var pendingConversationRequest: ConversationRequest?

    // MARK: - Pending Worktree (new-chat view)

    /// Filesystem path of a worktree the user created before sending the first
    /// message. Transferred onto the session state when `sendPrompt` allocates
    /// a session id; cleared when the new-chat view is reset or a different
    /// session is selected.
    public var pendingWorktreePath: String?
    /// Branch name companion to `pendingWorktreePath`.
    public var pendingWorktreeBranch: String?

    // MARK: - Placeholder Tracking

    public private(set) var pendingPlaceholderIds: Set<String> = []

    // MARK: - Input

    public var inputText = ""
    public var attachments: [Attachment] = []
    /// Projects explicitly selected via `@` mention in the current composer draft.
    public var selectedProjectMentions: [ProjectMentionSelection] = []
    public var draftProjectMentions: [String: [ProjectMentionSelection]] = [:]
    /// The agent message the next send replies to, in an agent conversation.
    public var agentReplyQuote: String?
    public var draftTexts: [String: String] = [:]
    public var draftQueues: [String: [QueuedMessage]] = [:]

    // MARK: - Message Queue

    public var messageQueue: [QueuedMessage] = []

    public func enqueueMessage(text: String, attachments: [Attachment]) {
        messageQueue.append(QueuedMessage(text: text, attachments: attachments))
    }

    public func dequeueMessage(id: UUID) {
        messageQueue.removeAll { $0.id == id }
    }

    public func dequeueNext() -> QueuedMessage? {
        guard !messageQueue.isEmpty else { return nil }
        return messageQueue.removeFirst()
    }

    // MARK: - Permission Queue

    public var pendingPermissions: [PermissionRequest] = []
    /// The pending permission whose detail modal is currently presented. Nil means
    /// only the queued-permission banner is showing (or the queue is empty). Set by
    /// the banner's tap action, cleared by the modal's close button / Esc / decision.
    public var presentedPermissionId: String?

    // MARK: - Computer Use Preview

    /// When true, the floating computer-use preview is collapsed into the banner
    /// above the chat input. Cleared when there is nothing left to preview.
    public var isComputerUsePreviewMinimized = false

    // MARK: - AskUserQuestion Response Handler

    /// Invoked by the question sheet when the user submits answers for an
    /// `AskUserQuestion` tool prompt. Parameters: (toolUseId, answersByQuestionIndex).
    /// Set by `AppState` at window init.
    public var submitQuestionAnswersHandler:
        (@MainActor @Sendable (String, [Int: AskUserQuestion.Answer]) -> Void)?

    /// Invoked by the question sheet when the user dismisses without answering.
    /// Resolves the underlying PreToolUse hook as `deny`. Parameter: toolUseId.
    public var skipQuestionHandler: (@MainActor @Sendable (String) -> Void)?

    // MARK: - Plan Decision Handler

    /// Invoked by the plan sheet when the user picks Accept / Accept-with-edits /
    /// Accept / reject decisions. Set by `AppState` at window init.
    public var planDecisionHandler: (@MainActor @Sendable (String, PlanDecisionAction) -> Void)?

    /// `ToolCall.id` of the plan whose sheet is currently presented. Nil means the
    /// sheet is closed (banner / inline chip may still be visible). Set by the
    /// banner's tap action and the inline chip; cleared by the sheet's close
    /// button / Esc / outside-tap. Closing the sheet is NOT a decline — the plan
    /// remains pending until a decision is recorded via `planDecisionHandler`.
    public var presentedPlanToolCallId: String?

    // MARK: - Code Review Countdown Handler

    /// Invoked by the interactive review-countdown card when the user taps
    /// "Stop Review" or "Start it now". Parameters: (parentSessionKey, action).
    /// Set by `AppState` at window init on desktop; left `nil` on mobile, which
    /// renders the countdown read-only (the buttons are hidden when this is nil).
    public var reviewCountdownHandler: (@MainActor @Sendable (String, ReviewCountdownAction) -> Void)?

    // MARK: - UI State

    public var interactiveTerminal: InteractiveTerminalState?
    @ObservationIgnored private var inspectorLayoutKey: String?
    public var inspectorLayout = InspectorLayout() {
        didSet {
            guard let inspectorLayoutKey, oldValue != inspectorLayout,
                  let data = try? JSONEncoder().encode(inspectorLayout) else { return }
            UserDefaults.standard.set(data, forKey: inspectorLayoutKey)
        }
    }

    public func restoreInspectorLayout(forKey key: String) {
        guard inspectorLayoutKey != key else { return }
        inspectorLayoutKey = nil
        let saved = UserDefaults.standard.data(forKey: key)
        if let saved, let layout = InspectorLayout.restore(from: saved) {
            inspectorLayout = layout
        }
        if let data = try? JSONEncoder().encode(inspectorLayout), data != saved {
            // Persist the browser's session ID even if the user leaves the layout at its default.
            UserDefaults.standard.set(data, forKey: key)
        }
        inspectorLayoutKey = key
    }

    /// The selected tab's kind in the focused inspector pane.
    public var inspectorSelection: InspectorTabKind? { inspectorLayout.selection }

    /// Selects the inspector tab showing `kind`, opening one if needed.
    @discardableResult
    public func revealInspector(_ kind: InspectorTabKind) -> UUID {
        inspectorLayout.tabs.reveal(kind)
    }

    /// Opens a new inspector tab. Singleton kinds reveal their existing tab.
    @discardableResult
    public func openInspectorTab(_ kind: InspectorTabKind) -> UUID {
        inspectorLayout.tabs.open(kind)
    }

    /// The main thread a side chat window belongs to. Set only on the
    /// `WindowState` that backs a side chat in the inspector.
    public var sideChatParentSessionID: String?

    /// Text the user chose to ask about in a side chat. The inspector consumes it.
    public var sideChatSelectionRequest: ChatSelectionRequest?

    /// The right inspector covers the chat, which floats above it as a compact bubble.
    public var inspectorExpanded = false
    /// Whether the floating chat bubble is collapsed to a single button.
    public var floatingChatMinimized = false
    /// Width of the main detail column, which an expanded inspector covers.
    public var detailColumnWidth: CGFloat = 0
    /// Currently-selected run profile in the toolbar picker. Persisted only in
    /// memory — re-selecting on relaunch is fine. Per-window so two windows
    /// can target different profiles in the same project.
    public var selectedRunProfileId: UUID?
    /// Whether the run-configurations editor sheet is open.
    public var showRunConfigurations: Bool = false
    /// Which run task each Run tab is displaying in this window.
    public var inspectorRunTaskIDs: [UUID: UUID] = [:]
    /// Bumped to request the active inspector terminal to clear its buffer.
    /// The selected Terminal tab reacts to changes in this value.
    public var clearTerminalRequest: UUID?
    public var inspectorFile: PreviewFile?
    public var diffFile: PreviewFile?
    /// A local video opened from a chat link, shown in a player sheet.
    public var playingVideo: PreviewFile?
    /// The local studio whose engine and setup agent sheet is open.
    public var studioSettingsKind: LocalStudioKind?
    /// Options the decision studio sends with its next question.
    public var decisionDraft = DecisionDraft()
    // MARK: - General Route

    /// The full-pane destination selected from the sidebar's "General" section.
    /// `nil` means a chat thread is showing.
    ///
    /// Replaces the former `showingBriefing` boolean now that General has more
    /// than one entry. `showingBriefing` / `showingTasks` remain as computed
    /// accessors so the existing call sites keep their original meaning: setting
    /// either to `false` returns the window to chat, exactly as before.
    public var generalRoute: GeneralRoute? = .tasks {
        didSet {
            if generalRoute != .agents { agentHubEntryRequested = false }
            // A pending thread load must not reopen chat after navigation.
            if let generalRoute, !generalRoute.hostsChat {
                cancelSessionSwitchTask()
            }
        }
    }

    public func openAgentHub() {
        cancelSessionSwitchTask()
        agentHubEntryRequested = true
        generalRoute = .agents
    }

    public var showingBriefing: Bool {
        get { generalRoute == .briefing }
        set { generalRoute = newValue ? .briefing : nil }
    }

    public var showingTasks: Bool {
        get { generalRoute == .tasks }
        set { generalRoute = newValue ? .tasks : nil }
    }

    /// The project whose task page (views, board, table) is open inside the
    /// Tasks route. `nil` shows the all-projects overview. Kept on the window
    /// so returning to Tasks from a chat lands on the same page.
    public var taskDetailProjectId: UUID?

    /// A task requested by an external link, consumed by the Tasks detail sheet.
    public var pendingTaskDetailId: UUID?

    public var showMarketplace = false
    /// Whether the New Project sheet is presented, and whether it opens with
    /// the cloud option selected.
    public var showNewProjectSheet = false
    public var newProjectPrefersCloud = false
    /// The local project whose "Link to Flowcy Project" sheet is open.
    public var linkCloudProjectId: UUID?
    /// Whether the global thread-search overlay is presented. Toggled by the
    /// toolbar magnifier button and the Cmd+K shortcut.
    public var showGlobalSearch = false
    public var chatCreationIntent: ChatCreationIntent?
    public var showModelPicker = false
    public var showEffortPicker = false
    public var showAntigravitySetup = false
    /// Per-session model override. When set, this model is used instead of the global default.
    /// Cleared when a new chat is started or a different session is selected.
    public var sessionModel: String?
    /// Per-session agent provider override. Kept with `sessionModel` so new
    /// sessions and resumes route to the correct runtime.
    public var sessionAgentProvider: AgentProvider?
    /// Effort pinned to this session. Desktop drafts look up the project's
    /// saved level for their current model until the first turn starts.
    public var sessionEffort: String?
    /// Per-session permission mode override. When set, overrides the global permissionMode.
    /// Cleared when a new chat is started or a different session is selected.
    public var sessionPermissionMode: PermissionMode?
    /// Per-session plan-mode toggle. Orthogonal to `sessionPermissionMode` — when true,
    /// the CLI is launched with `--permission-mode plan` regardless of the dropdown selection.
    /// Native backend plan mode used by task runs and mobile sessions.
    public var sessionPlanMode: Bool = false
    public var requestInputFocus = false
    public var isInitialized = false
    public var errorMessage: String?
    public var showError = false

    // MARK: - Window Kind

    public var isProjectWindow = false
    /// Opening a saved thread in the inspector must not change workspace navigation or restore defaults.
    public var isInspectorThread = false

    // MARK: - Focus Mode

    public var focusMode: Bool = false

    // MARK: - Session Switch Task

    private var sessionSwitchTask: Task<Void, Never>?

    public init() {}

    // MARK: - Internal Helpers

    public func insertPendingPlaceholder(_ id: String) {
        pendingPlaceholderIds.insert(id)
    }

    public func removePendingPlaceholder(_ id: String) {
        pendingPlaceholderIds.remove(id)
    }

    public func cancelSessionSwitchTask() {
        sessionSwitchTask?.cancel()
        finishSessionSwitchTask()
    }

    public func finishSessionSwitchTask() {
        sessionSwitchTask = nil
        if conversationOpening != nil { conversationOpening = nil }
    }

    public func setSessionSwitchTask(_ task: Task<Void, Never>) {
        sessionSwitchTask = task
    }

    // MARK: - Attachment Helpers

    public func addAttachment(_ attachment: Attachment) {
        attachments.append(attachment)
        if attachment.type == .image {
            insertImageToken(for: attachment)
        }
    }

    public func removeAttachment(_ id: UUID) {
        Attachment.remove(id, from: &attachments, text: &inputText)
    }

    /// Numeric index of an image attachment (1-based) in display order.
    public func imageIndex(for id: UUID) -> Int? {
        let imageOnly = attachments.filter { $0.type == .image }
        guard let i = imageOnly.firstIndex(where: { $0.id == id }) else { return nil }
        return i + 1
    }

    public func imageDisplayToken(for id: UUID) -> String? {
        guard let idx = imageIndex(for: id) else { return nil }
        return "[Image\(idx)]"
    }

    private func insertImageToken(for attachment: Attachment) {
        guard let token = imageDisplayToken(for: attachment.id) else { return }
        if inputText.isEmpty {
            inputText = token + " "
        } else if inputText.hasSuffix(" ") || inputText.hasSuffix("\n") {
            inputText.append(token + " ")
        } else {
            inputText.append(" \(token) ")
        }
    }
}
